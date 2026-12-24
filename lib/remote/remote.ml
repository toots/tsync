open Tsync_core
open Tsync_store

type source =
  | Stored of Chunk_key.t
  | Bytes of Bigstring.t
  | Lazy of (unit -> Bigstring.t)

exception Source_changed of string

let corruption_ttl = 5.
let presence_budget = 30.

type manifest_walk = {
  after : float;
  dir : string;
  walk : (Chunk_key.t -> unit) -> unit;
}

module Make (C : Context.S) = struct
  let d = C.domain
  let store = C.store
  let buffers = Rt.Semaphore.create ~name:"chunk-buffers" C.max_chunk_buffers
  let downloads = Rt.Semaphore.create ~name:"downloads" C.max_downloads

  (* Demand range reads have their own lane: queued behind whole-group
     prefetches, a reader's few bytes would miss their deadline. *)
  let ranges = Rt.Semaphore.create ~name:"range reads" C.max_downloads
  let resolved_chunk_size = Atomic.make None
  let resolving_chunk_size = Atomic.make false
  let stated_settings = Atomic.make `Unknown

  (* The main's chunk size, asked once in the background; a failure leaves it
     unknown, to be asked again by the next caller. *)
  let resolve_chunk_size () =
    if Atomic.compare_and_set resolving_chunk_size false true then
      Rt.spawn ~name:"chunk size" (fun () ->
          match
            let caps = store.capabilities (Key.domain_prefix d) in
            Atomic.set stated_settings
              (match caps.domain_settings with
                | Some s -> `Stated s
                | None -> `Unstated);
            caps.chunk_size
          with
            | Some cs
              when cs >= Chunking.chunk_size_min
                   && cs <= Chunking.chunk_size_max ->
                (match C.chunk_size_config with
                  | Some configured when configured <> cs ->
                      Log.err
                        "%s is configured with a chunk size of %d and its main \
                         states %d: nothing is written until they agree"
                        (Domain_name.to_string d) configured cs
                  | _ -> ());
                Atomic.set resolved_chunk_size (Some (`Stated cs))
            | Some cs ->
                Log.warn "ignoring the main's chunk size %d, out of range" cs;
                Atomic.set resolved_chunk_size (Some `Unstated)
            | None -> Atomic.set resolved_chunk_size (Some `Unstated)
            | exception e ->
                Log.info "the main's chunk size is unknown yet: %s"
                  (Printexc.to_string e);
                Atomic.set resolving_chunk_size false)

  (* 01 §3.5: the main's, which is binding on its clients; else the
     configured one; else the default. It never waits for the store, so a
     local write stays offline work: until the main's is learned the next
     choice is used. *)
  let chunk_size () =
    let own =
      Option.value ~default:Chunking.default_chunk_size C.chunk_size_config
    in
    match (Atomic.get resolved_chunk_size, C.chunk_size_config) with
      | Some (`Stated cs), Some configured when configured <> cs ->
          Fail.invalid
            "%s is configured with a chunk size of %d and its main states %d"
            (Domain_name.to_string d) configured cs
      | Some (`Stated cs), _ -> cs
      | Some `Unstated, _ -> own
      | None, _ ->
          resolve_chunk_size ();
          own

  let settings_learned = Atomic.make neg_infinity
  let refreshing_settings = Atomic.make false
  let settings_refresh = 60.

  let learn_settings () =
    let caps = store.capabilities (Key.domain_prefix d) in
    Atomic.set stated_settings
      (match caps.domain_settings with
        | Some s -> `Stated s
        | None -> `Unstated);
    Atomic.set settings_learned (Rt.now ())

  (* 05 §2.1: the domain-wide settings the main states, learned with its chunk
     size and asked again every [settings_refresh]. [wait] asks the main now
     when they are unknown. *)
  let stated ?(wait = false) () =
    (match Atomic.get stated_settings with
      | `Unknown when wait -> learn_settings ()
      | `Unknown -> resolve_chunk_size ()
      | _ ->
          if
            Rt.now () -. Atomic.get settings_learned > settings_refresh
            && Atomic.compare_and_set refreshing_settings false true
          then
            Rt.spawn ~name:"domain settings" (fun () ->
                Fun.protect
                  ~finally:(fun () -> Atomic.set refreshing_settings false)
                  (fun () ->
                    try learn_settings ()
                    with e when not (Rt.is_cancelled e) -> ())));
    Atomic.get stated_settings

  let marked_m = Mutex.create ()
  let marked : (string, unit) Hashtbl.t = Hashtbl.create 16
  let marked_at = ref neg_infinity

  let verifying_members () =
    List.filter
      (fun (m : Composite.member) ->
        m.role <> Composite.Backfill
        &&
          try (m.store.capabilities (Key.domain_prefix d)).verified
          with _ -> false)
      (Composite.members C.composite)

  (* 02 §4.7: a failed listing counts as nothing marked for that member, and is
     reported. *)
  let refresh_marked () =
    let found = Hashtbl.create 16 in
    List.iter
      (fun (m : Composite.member) ->
        match m.store.list_prefix (Key.corrupted d) with
          | l ->
              List.iter
                (fun (e : Store.entry) ->
                  Option.iter
                    (fun (_, c) ->
                      Hashtbl.replace found (Chunk_key.to_string c) ())
                    (Key.chunk_of_marker e.key))
                l
          | exception e ->
              Log.once
                ("corruption-list:" ^ m.name)
                Warn "cannot list corruption markers on %s: %s" m.name
                (Printexc.to_string e))
      (verifying_members ());
    Mutex.protect marked_m (fun () ->
        Hashtbl.reset marked;
        Hashtbl.iter (fun k () -> Hashtbl.replace marked k ()) found;
        marked_at := Rt.now ())

  let is_marked ck =
    if
      Mutex.protect marked_m (fun () ->
          Rt.now () -. !marked_at > corruption_ttl)
    then refresh_marked ();
    Mutex.protect marked_m (fun () ->
        Hashtbl.mem marked (Chunk_key.to_string ck))

  let forget_marked ck =
    Mutex.protect marked_m (fun () ->
        Hashtbl.remove marked (Chunk_key.to_string ck))

  let memo_m = Mutex.create ()
  let memo = Chunk_set.create ()
  let remembered ck = Mutex.protect memo_m (fun () -> Chunk_set.mem memo ck)
  let remember ck = Mutex.protect memo_m (fun () -> Chunk_set.add memo ck)
  let manifest_walk = Atomic.make None
  let manifest_index = Atomic.make None

  (* A chunk collected since the index was built seldom is the only one, so a
     refusal ends the index, one still being built included. *)
  let drop_memo cks =
    Mutex.protect memo_m (fun () ->
        List.iter (Chunk_set.remove memo) cks;
        Atomic.set manifest_walk None;
        Atomic.set manifest_index None)

  let gated () = (store.capabilities (Key.domain_prefix d)).gated

  (* The main may be down while a copy answers the presence check. *)
  let surely_gated () = try gated () with Fail.E _ -> false
  let indexing = Atomic.make false
  let presence_cost = ref 0.

  let index_manifests ?(after = presence_budget) ~dir walk =
    Atomic.set manifest_walk (Some { after; dir; walk })

  let indexed ck =
    match Atomic.get manifest_index with
      | None -> false
      | Some index -> Known_chunks.mem index ck

  let build_index { dir; walk; _ } =
    if gated () then (
      let start = Rt.now () in
      let index = Known_chunks.build ~dir walk in
      Mutex.protect memo_m (fun () ->
          if Atomic.get manifest_walk <> None then
            Atomic.set manifest_index (Some index));
      Log.info
        "%s: presence checks are slow; indexed the %d chunks of the local \
         manifests in %.1f s"
        (Domain_name.to_string d)
        (Known_chunks.cardinal index)
        (Rt.now () -. start))

  let retry_index_later () =
    Mutex.protect memo_m (fun () -> presence_cost := 0.);
    Atomic.set indexing false

  let spend_on_presence seconds =
    let spent =
      Mutex.protect memo_m (fun () ->
          presence_cost := !presence_cost +. seconds;
          !presence_cost)
    in
    match Atomic.get manifest_walk with
      | Some w
        when spent >= w.after && Atomic.compare_and_set indexing false true ->
          Rt.spawn ~name:"manifest index" (fun () ->
              try build_index w with
                | Stop.Stopping -> ()
                | e when not (Rt.is_cancelled e) ->
                    Log.warn "%s: cannot index the local manifests: %s"
                      (Domain_name.to_string d) (Printexc.to_string e);
                    retry_index_later ())
      | _ -> ()

  let present ck =
    let start = Rt.now () in
    let held = store.head_opt (Key.chunk d ck) <> None in
    if held then (
      if surely_gated () then remember ck;
      spend_on_presence (Rt.now () -. start));
    held

  (* 02 §4.1: a marked chunk is never deduplicated against; the memo and the
     index only spare a presence check. *)
  let known ~resendable ck =
    (not (is_marked ck))
    && (remembered ck || (resendable && indexed ck) || present ck)

  let put_chunk ck body =
    store.put (Key.chunk d ck) body;
    forget_marked ck;
    remember ck

  let get_chunk ck =
    Rt.Semaphore.with_slot downloads (fun () ->
        match store.get_opt (Key.chunk d ck) with
          | Some b -> b
          | None ->
              Fail.corrupt "chunk %s is on no store" (Chunk_key.to_string ck))

  let get_verified_chunk ck =
    let check b = Chunk_key.names ck b in
    let b = get_chunk ck in
    if check b then b
    else (
      let b = get_chunk ck in
      if check b then b
      else
        Fail.corrupt "chunk %s does not hash to its key after two reads"
          (Chunk_key.to_string ck))

  let get_chunk_range ck off len =
    Rt.Semaphore.with_slot ranges (fun () ->
        match store.get_range (Key.chunk d ck) off len with
          | Some b -> b
          | None ->
              Fail.corrupt "chunk %s is on no store" (Chunk_key.to_string ck))

  let chunk_bytes = function
    | Stored _ -> None
    | Bytes b -> Some b
    | Lazy f -> Some (f ())

  (* Chunks only: every chunk the manifest names is on the store when this
     returns. *)
  let upload_chunks ?(cancel = Atomic.make false) ?(progress = fun _ -> ())
      ?(sent = fun _ -> ()) ?(resendable = false) ~name ~size ~chunk_size ~times
      source =
    let count = Chunking.manifest_count ~size ~cs:chunk_size in
    (* The chunks go up in parallel, possibly on several domains, and a caller
       counting into a ref would lose updates. *)
    let m = Mutex.create () in
    let sent n = Mutex.protect m (fun () -> sent n)
    and progress n = Mutex.protect m (fun () -> progress n) in
    let one i =
      if Atomic.get cancel then raise Rt.Cancelled;
      Stop.check ();
      match source i with
        | Stored k -> k
        | src ->
            Rt.Semaphore.with_slot buffers (fun () ->
                let b = Option.get (chunk_bytes src) in
                let expected =
                  if size = 0 then 0 else Chunking.length ~size ~cs:chunk_size i
                in
                if Bigstring.length b <> expected then
                  raise (Source_changed name);
                let ck = Chunk_key.of_bigstring b in
                Fun.protect
                  ~finally:(fun () -> Fs.drop_mapped_pages b)
                  (fun () ->
                    if not (known ~resendable ck) then (
                      put_chunk ck b;
                      sent (Bigstring.length b));
                    progress (Bigstring.length b);
                    ck))
    in
    let keys = Rt.map_bounded ~width:2 one (List.init count Fun.id) in
    Manifest.make ~name ~size ~times ~chunk_size keys

  let slot parent leaf = Key.child d parent leaf

  let get_slot parent leaf =
    Option.map Bigstring.to_string (store.get_opt (slot parent leaf))

  let head_slot parent leaf = store.head_opt (slot parent leaf)

  let group_of key =
    let rel = Key.rel (Key.manifests d) key in
    rel

  let version_m = Mutex.create ()
  let last_version : (string, int64) Hashtbl.t = Hashtbl.create 64

  let next_version_ts group =
    Mutex.protect version_m (fun () ->
        let now = Int64.of_float (Unix.gettimeofday () *. 1e9) in
        let ts =
          match Hashtbl.find_opt last_version group with
            | Some l when now <= l -> Int64.succ l
            | _ -> now
        in
        (* Only a stamp not yet in the past can collide with the next one. *)
        if Hashtbl.length last_version > 1024 then
          Hashtbl.filter_map_inplace
            (fun _ l -> if l >= now then Some l else None)
            last_version;
        Hashtbl.replace last_version group ts;
        ts)

  (* data-model/backend §2.9: a write of the projection, failing as its put. *)
  let save_version ?body key =
    if C.versioning then (
      let body = match body with Some _ -> body | None -> store.get_opt key in
      match body with
        | Some body when Manifest.is_manifest body ->
            let group = group_of key in
            store.put (Key.version d ~group ~ns:(next_version_ts group)) body
        | _ -> ())

  (* A "missing chunks" refusal is the commit's to answer (publication §4.5):
     a projection writes what an entry already committed. *)
  let put_manifest ?(save = true) key (m : Manifest.t) =
    if save then save_version key;
    store.put key (Bigstring.of_string m.body)

  let list_versions parent leaf =
    let group = group_of (slot parent leaf) in
    List.filter_map
      (fun (e : Store.entry) ->
        let _, ts = Key.split_last (Key.to_string e.key) in
        Option.map (fun ns -> (ns, e)) (Int64.of_string_opt ts))
      (store.list_prefix
         (Key.as_prefix (Key.v (Key.prefix_to_string (Key.versions d) ^ group))))
    |> List.sort (fun (a, _) (b, _) -> compare b a)

  let all_versions ?folder () =
    let area = Key.versions d in
    let prefix = Key.prefix_to_string area in
    let listed =
      match folder with
        | None -> area
        | Some id -> Key.as_prefix (Key.v (prefix ^ Folder_id.to_string id))
    in
    let groups = Hashtbl.create 64 in
    List.iter
      (fun (e : Store.entry) ->
        let k = Key.to_string e.key in
        let rel =
          String.sub k (String.length prefix)
            (String.length k - String.length prefix)
        in
        let group, ts = Key.split_last rel in
        match Int64.of_string_opt ts with
          | Some ns ->
              Hashtbl.replace groups group
                ((ns, e)
                :: Option.value ~default:[] (Hashtbl.find_opt groups group))
          | None -> ())
      (store.list_prefix listed);
    Hashtbl.fold
      (fun group vs acc ->
        (group, List.sort (fun (a, _) (b, _) -> compare b a) vs) :: acc)
      groups []

  let get_version (e : Store.entry) =
    Bigstring.to_string (Store.get store e.key)
end
