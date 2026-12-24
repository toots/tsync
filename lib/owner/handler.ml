open Tsync_core
open Tsync_ipc
open Tsync_sync

type hooks = {
  changed : string list -> unit;
  reannounce : unit -> unit;
  frontend : unit -> Tsync_status.Status_report.frontend option;
}

let no_hooks =
  { changed = ignore; reannounce = ignore; frontend = (fun () -> None) }

type running = {
  id : int;
  kind : string;
  cancelled : bool Atomic.t;
  row : unit -> Tsync_status.Status_report.job;
}

type t = {
  domain : Tsync_domain.Domain.t;
  engine : (module Engine.S);
  hooks : hooks;
  background : (unit -> unit) -> unit;
  publish : Ipc.json -> int;
  stats : string list -> Tsync_status.Status_report.answer;
  stop : unit -> unit;
  dest_roots : string list;
  staging_roots : string list;
  answered_unreachable : bool Atomic.t;
  running : running option Atomic.t;
  subscribers : unit -> int;
  traffic : unit -> Tsync_status.Status_report.traffic;
  unnamed : int Atomic.t;  (** the last listing's or feed page's count *)
  owed : (float * int) option Atomic.t;  (** when [pendingBytes] was read *)
  pulls : Pulls.t option;  (** on a pulled tree *)
  vault : Vault.t;
  formats : Format_merge.t;
}

let page_limit = 1000
let feed_limit = 512
let event_ids = Atomic.make 0
let job_ids = Atomic.make 0

let no_traffic : Tsync_status.Status_report.traffic =
  { up_bytes = 0; up_rate = 0.; down_bytes = 0; down_rate = 0. }

(* android §4.2: a pulled tree's [changed] event names the folders concerned. *)
(* 08 §3.8: a host does not replay the fetches it holds for a paused domain. *)
let paused_field paused = if paused then [("paused", `Bool true)] else []
let dir_ref id = Names.ref_to_string (Names.dir_ref (Folder_id.to_string id))

let folders_changed ~domain ~(engine : (module Engine.S)) ~publish dirs =
  let (module E) = engine in
  (* 01 §2.3: no notice names the reserved folder or anything in it. *)
  let ref_of dir =
    if dir = "" then Some "root"
    else if Names.is_reserved dir then None
    else Option.map dir_ref (E.folder_id dir)
  in
  match List.sort_uniq compare (List.filter_map ref_of dirs) with
    | [] -> ()
    | refs ->
        ignore
          (publish
             (`Assoc
                ([
                   ("event", `String "changed");
                   ("domain", `String domain);
                   ("id", `Int (Atomic.fetch_and_add event_ids 1 + 1));
                 ]
                @ paused_field (E.is_paused ())
                @ [("refs", `List (List.map (fun r -> `String r) refs))])))

(* android §3.3: the breaker of every store that could answer a read is open. *)
let silent (domain : Tsync_domain.Domain.t) () =
  let mains =
    List.filter_map
      (fun ( (_ : Tsync_config.Config.backend),
             (m : Tsync_store.Composite.member) ) ->
        if m.role = Main then Some m.store.health else None)
      domain.members
  in
  mains <> [] && List.for_all Health.is_down mains

(* format-merge §6: a vault verb holds the vault's folder from its read to its
   write; a record verb an extension's before another's by name, then the
   vault's, and a passwords verb may add or read a TOTP record. *)
let on_vault f = Format_merge.locked Vault.folder f
let on_records f = Format_merge.locked Totp_verbs.folder (fun () -> on_vault f)

let on_passwords f =
  Format_merge.locked Passwords_verbs.folder (fun () -> on_records f)

(* vault §6.3, in the background; reading the list settles the keyring, which a
   verb rewriting it must not see change under it. *)
let announce_machines ~domain ~engine vault =
  Rt.spawn ~name:"vault machines" (fun () ->
      try on_vault (fun () -> ignore (Vault.announce ~domain ~engine vault))
      with Fail.E f -> Log.warn "vault: new machines not read: %s" f.reason)

(* vault §8.3: checked on the auto-lock watcher's period, holding the folders
   an export reads in format-merge §6's order. *)
let schedule_backups ~(domain : Tsync_domain.Domain.t) ~engine vault =
  if domain.domain.vault_backup <> None then
    Rt.spawn ~name:"vault backups" (fun () ->
        let rec loop () =
          match Stop.sleep (Float.min 10. (Atomic.get Vault.minute /. 4.)) with
            | exception Stop.Stopping -> ()
            | () when not (Vault.backup_due domain vault) -> loop ()
            | () ->
                (try
                   on_passwords (fun () ->
                       Vault.backup_tick ~domain ~engine
                         ~lazy_tree:domain.lazy_tree vault)
                 with
                  | (Stop.Stopping | Rt.Cancelled) as e -> raise e
                  | e ->
                      Log.warn "vault: no backup written: %s"
                        (Fail.classify e).reason);
                loop ()
        in
        try loop () with Stop.Stopping -> ())

let vault_reads pulls =
  {
    Vault.for_listing =
      (fun ~pull dir ->
        let v = Pulls.for_listing pulls ~pull dir in
        { pulled_at = v.pulled_at; outdated = v.outdated; offline = v.offline });
    before_mutation = Pulls.before_mutation pulls;
  }

let create ?(subscribers = fun () -> 0) ?(traffic = fun () -> no_traffic)
    ?(background =
      let one_at_a_time = Rt.Fmutex.create () in
      fun f ->
        Rt.spawn ~name:"share preview" (fun () ->
            Rt.Fmutex.with_lock one_at_a_time f)) ?pull_params
    ~(domain : Tsync_domain.Domain.t) ~engine ~hooks ~publish ~stats ~stop
    ~dest_roots ~staging_roots () =
  let name = Domain_name.to_string domain.name in
  let pulls =
    if domain.lazy_tree then
      Some
        (Pulls.create ?params:pull_params ~engine ~silent:(silent domain)
           ~changed:(folders_changed ~domain:name ~engine ~publish)
           ~recovered:(fun () ->
             ignore
               (publish
                  (`Assoc
                     [
                       ("event", `String "recovered");
                       ("domain", `String name);
                       ("id", `Int (Atomic.fetch_and_add event_ids 1 + 1));
                     ])))
           ())
    else None
  in
  let t =
    {
      pulls;
      subscribers;
      traffic;
      unnamed = Atomic.make 0;
      owed = Atomic.make None;
      domain;
      engine;
      hooks;
      background;
      publish;
      stats;
      stop;
      dest_roots;
      staging_roots;
      answered_unreachable = Atomic.make false;
      running = Atomic.make None;
      vault = Vault.create ?reads:(Option.map vault_reads pulls) ();
      formats = Format_merge.create ();
    }
  in
  (* format-merge §3.1, §3.2, each with its fold alone and its locks taken in
     §6's order. *)
  Format_merge.register t.formats
    {
      name = "vault-keyring";
      folder = Vault.folder;
      settle =
        (fun () -> on_vault (fun () -> ignore (Vault.read ~domain engine)));
    };
  Format_merge.register t.formats
    {
      name = "passwords-records";
      folder = Passwords_verbs.folder;
      settle =
        (fun () ->
          on_passwords (fun () ->
              Passwords_verbs.fold ~domain ~engine ~lazy_tree:domain.lazy_tree
                t.vault));
    };
  Format_merge.register t.formats
    {
      name = "totp-records";
      folder = Totp_verbs.folder;
      settle =
        (fun () ->
          on_records (fun () ->
              Totp_verbs.fold ~domain ~engine ~lazy_tree:domain.lazy_tree
                t.vault));
    };
  (* vault §6.3: the domain's status reports new machines from the start, the
     keystore's K included. *)
  announce_machines ~domain ~engine t.vault;
  schedule_backups ~domain ~engine t.vault;
  t

let domain_name t = Domain_name.to_string t.domain.name

let notify_folders t dirs =
  if t.pulls <> None then
    folders_changed ~domain:(domain_name t) ~engine:t.engine ~publish:t.publish
      dirs

(* format-merge §2 rule 1: the engine's changes; a copy a settling just moved
   away is no longer there and schedules nothing. *)
let copies_arrived t keys =
  let (module E : Engine.S) = t.engine in
  Format_merge.arrived t.formats
    ~present:(fun path -> E.kind path = `File)
    ~spawn:(fun f -> Rt.spawn ~name:"format merge" f)
    keys

(* vault §6.3: an entry arriving in the machine list is announced at once. *)
let keys_changed t keys =
  notify_folders t (List.map Names.parent_of keys);
  if List.exists (fun k -> Names.parent_of k = Vault.machines_folder) keys then
    announce_machines ~domain:t.domain ~engine:t.engine t.vault

(* format-merge §2 rule 1: at owner start, the copies already in a format's
   folder, whatever their arrival. *)
let sweep_copies t =
  let (module E : Engine.S) = t.engine in
  copies_arrived t
    (List.concat_map
       (fun dir ->
         if E.kind dir <> `Dir then []
         else
           List.map
             (fun (e : E.entry) -> Names.join dir e.name)
             (E.list_children dir))
       (Format_merge.registered_folders t.formats))

let event t name fields =
  let (module E : Engine.S) = t.engine in
  `Assoc
    ([
       ("event", `String name);
       ("domain", `String (domain_name t));
       ("id", `Int (Atomic.fetch_and_add event_ids 1 + 1));
     ]
    @ paused_field (E.is_paused ())
    @ fields)

let invalid fmt = Fail.invalid fmt

(* The reference of the folder holding [path], [None] when it has no id on
   this client. *)
let parent_ref_of (module E : Engine.S) path =
  if path = "" then Some "root"
  else Option.map dir_ref (E.folder_id (Names.parent_of path))

(* 08 §2.3: [None] when the row's container has no id on this client. *)
let row (module E : Engine.S) ~root_name ~read_only ~parent_ref path :
    Protocol.row option =
  let st, availability = E.stat_with_availability path in
  let ref_ =
    if path = "" then Some "root"
    else (
      match st.kind with
        | `Dir -> Option.map dir_ref st.folder_id
        | `File | `Symlink ->
            Option.map
              (fun id -> Names.ref_to_string (Names.File_id id))
              (Tsync_checkout.Mirror.file_id E.mirror path))
  in
  match (ref_, parent_ref) with
    | Some ref_, Some parent_ref ->
        let name = if path = "" then root_name else Names.leaf_of path in
        let file kind =
          {
            Protocol.ref_;
            parent_ref;
            name;
            kind;
            size = st.size;
            times = st.times;
            etag = st.etag;
            is_uploaded = not st.staged;
            content_id = None;
            symlink_target = None;
            read_only;
            availability = None;
          }
        in
        Some
          (match st.kind with
            | `Dir ->
                {
                  (file `Dir) with
                  size = 0;
                  times = { mtime = 0; created = 0 };
                  is_uploaded = true;
                  etag =
                    (match st.folder_id with
                      | Some id when path <> "" -> Folder_id.to_string id
                      | _ -> ".tsync-root");
                }
            | `Symlink ->
                {
                  (file `Symlink) with
                  symlink_target = st.target;
                  content_id = st.content_id;
                }
            | `File ->
                {
                  (file `File) with
                  content_id = st.content_id;
                  availability =
                    Option.map
                      (function
                        | `Online_only -> Protocol.Online_only
                        | `Cached -> Cached
                        | `Pinned until -> Pinned until)
                      (Lazy.force availability);
                })
    | _ -> None

let row_of ?parent_ref t path =
  let parent_ref =
    match parent_ref with
      | Some known -> known
      | None -> parent_ref_of t.engine path
  in
  row t.engine ~root_name:(domain_name t) ~read_only:t.domain.domain.read_only
    ~parent_ref path

(* 08 §3.6 step 7, §3.7: an item gone or unreadable since its name was read is
   reported apart from one that cannot be named, never as a failed request. *)
let readable_row ?parent_ref t path =
  match row_of ?parent_ref t path with
    | row -> `Row row
    | exception e when not (Rt.is_cancelled e) -> `Unreadable e

let row_or_unnamed t path =
  match row_of t path with
    | Some r -> r
    | None ->
        Fail.raise_ Fail.Unprepared "%s cannot be named on this client" path

(* 01 §2.3: no reference names the reserved root folder or anything in it. *)
let unreserved path =
  Names.check_unreserved path;
  path

(* 08 §2.2: resolution mints nothing, and an f: reference never answers for a
   folder. *)
let resolve_ref (module E : Engine.S) s =
  unreserved
  @@
    match Names.parse_ref s with
    | Error () -> invalid "malformed item reference %S" s
    | Ok Root -> ""
    | Ok (Dir id) -> (
        match Option.bind (Folder_id.of_string id) E.path_of_id with
          | Some p -> p
          | None -> Fail.absent "%s: no such folder" s)
    | Ok (File_id id) -> (
        match Tsync_checkout.Mirror.path_of_file_id E.mirror id with
          | Some p when E.kind p = `File -> p
          | _ -> Fail.absent "%s: no such file" s)
    | Ok (File (id, leaf)) -> (
        match Option.bind (Folder_id.of_string id) E.path_of_id with
          | Some parent ->
              let p = Names.join parent leaf in
              if E.kind p = `File then p else Fail.absent "%s: no such file" s
          | None -> Fail.absent "%s: no such file" s)

let resolve_rel (module E : Engine.S) rel =
  let parts = String.split_on_char '/' rel in
  if rel <> "" && List.exists (fun c -> c = "" || c = "." || c = "..") parts
  then invalid "malformed relative path %S" rel;
  Names.check_unreserved rel;
  if E.kind rel = `Absent then Fail.absent "%s: not found" rel;
  rel

(* 08 §3.5: a destination is a parent folder and a valid leaf. *)
let destination t (d : Protocol.destination) =
  let (module E : Engine.S) = t.engine in
  let parent = resolve_ref t.engine d.parent_ref in
  if E.kind parent <> `Dir then invalid "parentRef does not name a folder";
  if not (Names.valid_leaf d.name) then invalid "invalid name %S" d.name;
  unreserved (Names.join parent d.name)

let target t : Protocol.target -> string = function
  | Ref r -> resolve_ref t.engine r
  | Rel rel -> resolve_rel t.engine rel
  | Child d ->
      let (module E : Engine.S) = t.engine in
      let path = destination t d in
      if E.kind path = `Absent then Fail.absent "%s: not found" d.name;
      path

(* 08 §3.3: [exists] carries the occupant's row when it can be named. *)
exception Occupied of Fail.t * Protocol.row

let occupied t path f =
  try f ()
  with Fail.E ({ kind = Exists; _ } as fail) as e -> (
    match row_of t path with
      | Some r -> raise (Occupied (fail, r))
      | None | (exception _) -> raise e)

(* 08 §3.5: the reply's row describes exactly the bytes written. The content
   is read again after the transfer; a change in between is served again. *)
let transfer_attempts = 3

let serving t path dest f =
  let identity (r : Protocol.row) = (r.content_id, r.etag, r.size, r.times) in
  let rec go n =
    let before = row_or_unnamed t path in
    let result = f () in
    let after = row_or_unnamed t path in
    if identity before = identity after then (result, after)
    else (
      Fs.unlink_quiet dest;
      if n <= 1 then
        Fail.raise_ Fail.Load "%s changed while it was being served" path;
      go (n - 1))
  in
  go transfer_attempts

(* A host's whole-file fetch is traffic nobody typed a command for: the log
   says which file, and why one failed. *)
let fetching path f =
  let started = Rt.now () in
  match f () with
    | (_, (item : Protocol.row)) as r ->
        Log.info "fetched %s: %s in %.1f s" path (Narrate.size item.size)
          (Rt.now () -. started);
        r
    | exception e
      when (not (Rt.is_cancelled e)) && (Fail.classify e).kind <> Fail.Paused ->
        Log.info "fetch of %s failed after %.1f s: %s" path
          (Rt.now () -. started)
          (Fail.to_string (Fail.classify e));
        raise e

(* 08 §3.4: per-file failures are counted and do not stop the walk. *)
let files_under t path =
  let (module E : Engine.S) = t.engine in
  if E.kind path = `Dir then
    E.atomically (fun () ->
        List.filter_map
          (fun (p, (st : Local_ops.stat)) ->
            if st.kind = `File then Some p else None)
          (E.list_tree path))
  else [path]

(* android §3.2 rule 4: each folder is pulled as the walk reaches it; the
   target's own pull failing fails the walk, a folder's below it is one failed
   item. *)
let pulled_files_under t pulls path =
  let (module E : Engine.S) = t.engine in
  let rec walk dir =
    List.concat_map
      (fun (e : E.entry) ->
        let p = Names.join dir e.name in
        if not e.is_dir then [`File p]
        else (
          match Pulls.for_walk pulls p with
            | () -> walk p
            | exception e when not (Rt.is_cancelled e) -> [`Unread (p, e)]))
      (E.list_children dir)
  in
  if E.kind path = `Dir then (
    Pulls.for_walk pulls path;
    walk path)
  else [`File path]

let each_item items f =
  let ok = ref 0 and failed = ref 0 and last = ref None in
  let failure p e =
    incr failed;
    last := Some (Fail.classify e);
    Log.info "%s: %s" p (Printexc.to_string e)
  in
  List.iter
    (function
      | `Unread (p, e) -> failure p e
      | `File p -> (
          match f p with
            | () -> incr ok
            | exception e when not (Rt.is_cancelled e) -> failure p e))
    items;
  (match !last with
    | Some f when !ok = 0 && f.kind = Unreachable -> raise (Fail.E f)
    | _ -> ());
  (!ok, !failed)

(* android §4.2: an item of these folders changed state. *)
let state_changed t path =
  let (module E : Engine.S) = t.engine in
  notify_folders t [(if E.kind path = `Dir then path else Names.parent_of path)]

(* 08 §2.3: the last count of items a listing or feed page could not name,
   reported by [status]. *)
let note_unnamed t n =
  Atomic.set t.unnamed n;
  n

let each_file t path f =
  each_item (List.map (fun p -> `File p) (files_under t path)) f

(* 08 §3.7: [None] skips a child gone or unreadable since its name was read;
   [Some None] is one that cannot be named. *)
let served_row ?parent_ref t dir name =
  match readable_row ?parent_ref t (Names.join dir name) with
    | `Row row -> Some row
    | `Unreadable _ -> None

let list_dir t dir ~after ~limit ~pull : Protocol.page =
  let (module E : Engine.S) = t.engine in
  let path = target t dir in
  if E.kind path <> `Dir then invalid "not a folder";
  let view =
    Option.map
      (fun pulls ->
        if after = None then Pulls.for_listing pulls ~pull path
        else Pulls.continued pulls path)
      t.pulls
  in
  let after = Option.value ~default:"" after in
  let limit = Option.value ~default:page_limit limit in
  if limit < 1 then invalid "limit must be positive";
  let names =
    List.filter (fun n -> String.compare n after > 0) (E.child_names path)
  in
  let rec take n acc = function
    | x :: rest when n > 0 -> take (n - 1) (x :: acc) rest
    | rest -> (List.rev acc, rest <> [])
  in
  let page, more = take limit [] names in
  (* A folder whose id cannot be read leaves each row to read it, and fail, as
     its own. *)
  let parent_ref =
    match Option.map dir_ref (E.folder_id path) with
      | known -> Some known
      | exception e when not (Rt.is_cancelled e) -> None
  in
  let rows = List.filter_map (served_row ?parent_ref t path) page in
  {
    items = List.filter_map Fun.id rows;
    next =
      (match (more, List.rev page) with
        | true, last :: _ -> Some last
        | _ -> None);
    unnamed = note_unnamed t (List.length (List.filter Option.is_none rows));
    pulled_at = Option.bind view (fun (v : Pulls.view) -> v.pulled_at);
    outdated =
      (match view with Some (v : Pulls.view) -> v.outdated | None -> false);
    offline =
      (match view with Some (v : Pulls.view) -> v.offline | None -> false);
  }

exception Unreadable_item

(* 08 §3.6 step 6: names come from the folder-id index, which keeps an id after
   its marker went, and from the file id the applied log recorded, so an op
   names its item even after it moved or went; [None] counts as unnamed. *)
let render_feed_op t (o : Applied.op) : Protocol.feed_op option =
  let (module E : Engine.S) = t.engine in
  let module M = Tsync_checkout.Mirror in
  let parent_ref path =
    Option.map dir_ref (M.lookup_id_removed E.mirror (Names.parent_of path))
  in
  let file_ref path =
    match o.fid with Some id -> Some id | None -> M.file_id E.mirror path
  in
  let item_at path =
    match readable_row t path with
      | `Row row -> row
      | `Unreadable e ->
          Log.warn "%s: %s cannot be read for the change feed: %s"
            (domain_name t) path (Printexc.to_string e);
          raise Unreadable_item
  in
  let file_item fid = Option.bind (M.path_of_file_id E.mirror fid) item_at in
  let dir_item id = Option.bind (M.key_of_id E.mirror id) item_at in
  let folder_id path given =
    match given with
      | Some id -> Some id
      | None -> M.lookup_id_removed E.mirror path
  in
  let leaf = Names.leaf_of in
  let ( let* ) = Option.bind in
  match o.op with
    | Put { path; _ } ->
        let* fid = file_ref path in
        let* parent_ref = parent_ref path in
        Some
          (Protocol.Put_op
             {
               ref_ = Names.ref_to_string (File_id fid);
               parent_ref;
               name = leaf path;
               item = file_item fid;
             })
    | Delete path ->
        let* fid = file_ref path in
        let* parent_ref = parent_ref path in
        Some
          (Protocol.Delete_op
             {
               ref_ = Names.ref_to_string (File_id fid);
               parent_ref;
               name = leaf path;
             })
    | Mkdir { path; id } ->
        let* id = folder_id path id in
        let* parent_ref = parent_ref path in
        Some
          (Protocol.Mkdir_op
             {
               ref_ = dir_ref id;
               parent_ref;
               name = leaf path;
               item = dir_item id;
             })
    | Rmdir { path; id } ->
        let* id = folder_id path id in
        let* parent_ref = parent_ref path in
        Some
          (Protocol.Rmdir_op
             {
               id = Folder_id.to_string id;
               ref_ = dir_ref id;
               parent_ref;
               name = leaf path;
             })
    | Rename { src; dst; is_dir; id; _ } ->
        let* ref_, id, item =
          if is_dir then
            let* id = folder_id dst id in
            Some (dir_ref id, Some (Folder_id.to_string id), dir_item id)
          else
            let* fid = file_ref dst in
            Some (Names.ref_to_string (File_id fid), None, file_item fid)
        in
        let* src_parent_ref = parent_ref src in
        let* parent_ref = parent_ref dst in
        Some
          (Protocol.Rename_op
             {
               is_dir;
               id;
               src_ref = ref_;
               src_parent_ref;
               ref_;
               parent_ref;
               name = leaf dst;
               item;
             })

(* An item resolved but unreadable drops its op into [unnamed] (§3.6 step 7):
   failing the page would make the consumer retry it forever. An item gone since
   keeps its op, which a later op completes. *)
let feed_op t o = try render_feed_op t o with Unreadable_item -> None

let changes t ~anchor ~limit : Protocol.changes =
  let (module E : Engine.S) = t.engine in
  let limit = Option.value ~default:feed_limit limit in
  if limit < 1 then invalid "limit must be positive";
  match E.changes_since anchor ~limit with
    | `Stale -> Stale
    | `Page (cursor, more, ops) ->
        let shown (o : Applied.op) =
          not (List.exists Names.is_reserved (Op.paths o.op))
        in
        let rendered = List.map (feed_op t) (List.filter shown ops) in
        Changes
          {
            cursor;
            more;
            ops = List.filter_map Fun.id rendered;
            unnamed =
              note_unnamed t (List.length (List.filter Option.is_none rendered));
          }

(* 08 §3.7: the first page walks the mirror and keeps the walk; later pages read
   the kept file from the cursor's offset. An entry whose path no longer
   resolves is skipped: the feed reports its change. *)
let walk_file t =
  let (module E : Engine.S) = t.engine in
  Filename.concat
    (Filename.concat (Tsync_checkout.Mirror.root E.mirror) "scratch")
    ".tsync-walk"

(* Depth first, each folder's children in bytewise order of names. *)
let walk_domain t emit =
  let (module E : Engine.S) = t.engine in
  let skipped = ref 0 in
  let rec walk dir container =
    List.iter
      (fun (e : E.entry) ->
        let path = Names.join dir e.name in
        if e.is_dir then (
          match E.folder_id path with
            | None -> incr skipped
            | Some id ->
                emit
                  {
                    Kept_walk.path;
                    container;
                    kind = `Dir;
                    size = 0;
                    mtime = 0;
                  };
                walk path (Folder_id.to_string id))
        else
          emit
            {
              Kept_walk.path;
              container;
              kind = `File;
              size = e.st.size;
              mtime = e.st.times.mtime;
            })
      (List.sort
         (fun (a : E.entry) b -> String.compare a.name b.name)
         (E.list_children dir))
  in
  walk "" (Folder_id.to_string Folder_id.root);
  !skipped

(* A pulled tree's walk goes to disk as it is made, in walk order; a full
   tree's is sorted by path first. *)
let produce_walk t emit =
  if t.pulls <> None then walk_domain t emit
  else (
    let entries = ref [] in
    let skipped = walk_domain t (fun e -> entries := e :: !entries) in
    List.iter emit
      (List.sort
         (fun (a : Kept_walk.entry) b -> String.compare a.path b.path)
         !entries);
    skipped)

let list_all t ~after ~limit : Protocol.listing =
  let limit = Option.value ~default:page_limit limit in
  if limit < 1 then invalid "limit must be positive";
  let file = walk_file t in
  let cursor, unnamed =
    match after with
      | Some c -> (Some c, 0)
      | None -> (
          let skipped = ref 0 in
          match
            Kept_walk.write file (fun emit ->
                skipped := produce_walk t emit;
                !skipped)
          with
            | _ -> (Kept_walk.first_cursor file, !skipped)
            | exception e ->
                Log.warn "%s: the kept walk could not be written: %s"
                  (domain_name t) (Printexc.to_string e);
                (None, !skipped))
  in
  match cursor with
    | None -> Walk_stale
    | Some cursor -> (
        match Kept_walk.page file ~cursor ~limit with
          | `Stale -> Walk_stale
          | `Page (paths, next) ->
              let rows =
                List.map
                  (fun p ->
                    match readable_row t p with
                      | `Row row -> row
                      | `Unreadable _ -> None)
                  paths
              in
              Listed
                {
                  items = List.filter_map Fun.id rows;
                  next;
                  unnamed = note_unnamed t unnamed;
                  pulled_at = None;
                  outdated = false;
                  offline = false;
                })

let event_json t ev = event t (Protocol.event_name ev) []
let publish_event t ev = t.publish (event_json t ev)

let print_line = function
  | Protocol.Started _ -> ()
  | Out s -> Display.out s
  | Narration s -> (Display.narrate ()).say s
  | Progress { text = ""; _ } -> Display.clear ()
  | Progress { text; fraction } -> (Display.narrate ()).progress ?fraction text

(* A job reports every unit; over a socket a few a second are enough, and the
   latest held back goes before any other line, so what is shown is current. *)
let progress_every = 0.25

let throttled send =
  let last = ref 0. and held = ref None in
  fun (l : Protocol.line) ->
    match l with
      | Progress { text; _ } when text <> "" ->
          let now = Unix.gettimeofday () in
          if now -. !last >= progress_every then (
            last := now;
            held := None;
            send l)
          else held := Some l
      | _ ->
          Option.iter send !held;
          held := None;
          send l

(* 07 §4.6 JOB_REPORT_INTERVAL. *)
let job_report_interval = 10.

(* A job's fraction as the report's counts, and an ETA from its own rate; none
   before anything moved or once it is done. *)
let job_progress ~started = function
  | Some f when f > 0. && f < 1. ->
      let finished = int_of_float (f *. 100.) in
      Some
        {
          Tsync_status.Status_report.total = 100;
          skipped = 0;
          finished;
          handled = finished;
          remaining = 100 - finished;
          eta = Some ((Rt.now () -. started) *. (1. -. f) /. f);
        }
  | _ -> None

(* 07 §4.6: a missing supervisor is the ordinary case, and reporting never
   decides whether a job runs. *)
let send_report job =
  match Tsync_status.Status_report.job_to_yojson job with
    | `Assoc fields ->
        Ipc.advisory
          (Tsync_config.Paths.supervisor_socket ())
          (`Assoc (("action", `String "report") :: fields))
    | _ -> ()

(* 07 §2.5: one job per domain at a time. *)
let run_job t ~send ~narrate job =
  let kind = Jobs.kind job in
  let latest = Atomic.make ("", None) and started = Rt.now () in
  let row state error : Tsync_status.Status_report.job =
    let text, fraction = Atomic.get latest in
    {
      pid = Pid.self ();
      kind;
      domain = Some (domain_name t);
      state;
      error;
      progress = job_progress ~started fraction;
      step = (if text = "" || state <> `Running then None else Some text);
    }
  in
  let me =
    {
      id = Atomic.fetch_and_add job_ids 1 + 1;
      kind;
      cancelled = Atomic.make false;
      row = (fun () -> row `Running None);
    }
  in
  if not (Atomic.compare_and_set t.running None (Some me)) then
    Fail.raise_ Fail.Load "busy: %s is running on %s"
      (match Atomic.get t.running with
        | Some j -> Printf.sprintf "tsync %s (job %d)" j.kind j.id
        | None -> "another job")
      (domain_name t);
  let report state ?error () = send_report (row state error) in
  let finished = Atomic.make false in
  (* Pitfall C-7.10: everything after the claim runs under the finally that
     frees the slot, which it does before anything that can raise. *)
  let outcome =
    Fun.protect
      ~finally:(fun () ->
        Atomic.set finished true;
        Atomic.set t.running None;
        Usage.release ();
        try send (Protocol.Progress { text = ""; fraction = None })
        with e when not (Rt.is_cancelled e) -> ())
      (fun () ->
        report `Running ();
        Rt.spawn ~name:"job report" (fun () ->
            let rec loop () =
              Stop.sleep job_report_interval;
              if not (Atomic.get finished) then (
                report `Running ();
                loop ())
            in
            loop ());
        send (Protocol.Started me.id);
        match
          Jobs.run
            {
              out = (fun s -> send (Out s));
              narrate =
                {
                  say =
                    (if narrate then fun s -> send (Narration s) else ignore);
                  progress =
                    (fun ?fraction text ->
                      Atomic.set latest (text, fraction);
                      send (Progress { text; fraction }));
                };
              cancelled =
                (fun () -> Atomic.get me.cancelled || Stop.requested ());
            }
            t.domain t.engine job
        with
          | code -> Ok code
          | exception e -> Error e)
  in
  match outcome with
    | Ok code ->
        report
          (if code = 0 then `Done else `Failed)
          ?error:(if code = 0 then None else Some "finished with failures")
          ();
        code
    | Error e ->
        report `Failed ~error:(Fail.classify e).reason ();
        raise e

let cancel t id =
  match Atomic.get t.running with
    | Some j when j.id = id ->
        Atomic.set j.cancelled true;
        true
    | _ -> false

(* 08 §3.3 [pendingBytes]: the size of every edit not uploaded yet, which
   reads the staged tree, so a menu polling [status] reads it at most every
   [owed_window]. *)
let owed_window = 5.

let pending_bytes t now =
  let (module E : Engine.S) = t.engine in
  match Atomic.get t.owed with
    | Some (at, bytes) when now -. at < owed_window -> bytes
    | _ ->
        let bytes = (E.activity ()).bytes_owed in
        Atomic.set t.owed (Some (now, bytes));
        bytes

(* 08 §3.3, one request. *)

(** A write as made under its hold:
    - [path]: the key the write named
    - [written]: where its content went, [path] unless it landed aside
    - [item]: the row at [path]
    - [aside]: the row at [written] when it is not [path] *)
type written = {
  path : string;
  written : string;
  item : Protocol.row;
  aside : Protocol.row option;
}

(* setup-link §5.3: a domain this machine serves needs the address clients
   reach it at, which only [tsync config share --url] is given. *)
let setup_link (d : Tsync_domain.Domain.t) ~status expires =
  let module S = Tsync_setup_link.Sharing in
  let name = Domain_name.to_string d.name in
  if
    List.exists
      (fun (f : Tsync_config.Config.frontend) -> f.ftype = "http-proxy")
      d.domain.frontends
  then
    Fail.invalid
      "%s is served by this machine: run tsync config share %s --url with the \
       address clients reach it at"
      name name;
  let look _ =
    match (status () : Protocol.vault_status).appearance with
      | Some a ->
          Some { Tsync_setup_link.Setup_link.color = a.color; icon = a.icon }
      | None -> None
      | exception Fail.E _ -> None
  in
  let expires =
    Unix.gettimeofday ()
    +. Option.value ~default:Tsync_setup_link.Setup_link.default_expiry expires
  in
  match S.make ~served:(fun _ -> None) ~look ~expires d.config [d.domain] with
    | Ok (link, stored) ->
        {
          Protocol.url = Tsync_setup_link.Setup_link.link_to_string link;
          expires = stored.expires;
        }
    | Error (Refused m) -> Fail.invalid "%s" m
    | Error (Failed m) -> Fail.raise_ Unexplained "%s" m

let act : type a. t -> send:(Protocol.line -> unit) -> a Protocol.request -> a =
 fun t ~send req ->
  let (module E : Engine.S) = t.engine in
  (* 08 §2.2: an i: reference waits for the file-id index outside the hold.
     ponytail: every mutation waits, which differs only after a crash, while
     the index rebuilds. *)
  let mutate f =
    Tsync_checkout.Mirror.await_file_ids E.mirror;
    E.atomically f
  in
  (* android §3.2 rule 2, before the hold: an existence check sees peers'
     entries. *)
  let pull_destination (d : Protocol.destination) =
    Option.iter
      (fun pulls ->
        match resolve_ref t.engine d.parent_ref with
          | dir -> Pulls.before_mutation pulls dir
          | exception _ -> ())
      t.pulls
  in
  let refreshed path =
    Option.iter (fun p -> Pulls.before_open p path) t.pulls
  in
  let vault f =
    f ~domain:t.domain ~engine:t.engine ~lazy_tree:t.domain.lazy_tree t.vault
  in
  match req with
    | Ping -> ()
    | Vault_init passphrase -> on_vault (fun () -> vault Vault.init passphrase)
    | Vault_unlock r -> (
        on_vault (fun () ->
            vault (Vault.unlock ?secret_key:r.secret_key) r.credential);
        (* The vault is unlocked whatever the fold does: one left now runs at
           the next verb. Its locks after the unlock's, in format-merge §6's
           order. pitfall A-4.18 *)
          try on_records (fun () -> vault Totp_verbs.fold) with
          | (Stop.Stopping | Rt.Cancelled) as e -> raise e
          | e ->
              Log.warn "totp: the fold after unlock is left: %s"
                (Fail.classify e).reason)
    | Vault_slots -> on_vault (fun () -> vault Vault.slots)
    | Vault_lock `Screen -> on_vault (fun () -> vault Vault.screen_locked)
    | Vault_lock ((`Lock | `Forget) as how) ->
        on_vault (fun () ->
            vault (Vault.lock ~forget_secret_key:(how = `Forget)))
    | Vault_appearance c ->
        on_vault (fun () ->
            vault (Vault.set_appearance ~color:c.set_color ~icon:c.set_icon))
    | Vault_passphrase r ->
        on_vault (fun () ->
            vault
              (Vault.passphrase ~new_secret_key:r.new_secret_key)
              r.passphrase)
    | Vault_delete confirm ->
        on_vault (fun () ->
            Vault.delete ~domain:t.domain ~engine:t.engine
              ~lazy_tree:t.domain.lazy_tree ~confirm t.vault)
    | Vault_status pull -> on_vault (fun () -> vault (Vault.status ~pull))
    | Vault_kit passphrase -> on_vault (fun () -> vault Vault.kit passphrase)
    (* vault §8.2: an export reads, and an import writes, every extension's
       records. *)
    | Vault_export r ->
        on_passwords (fun () -> vault (Vault.export ~path:r.path) r.passphrase)
    | Vault_import r ->
        on_passwords (fun () -> vault (Vault.import ~path:r.path) r.unseal)
    | Vault_backup_key -> on_vault (fun () -> vault Vault.new_backup_key ())
    | Vault_machines name ->
        on_vault (fun () -> vault (Vault.list_machines ?name))
    | Vault_rekey r ->
        (* vault §7.2 re-encrypts every extension's records. *)
        on_passwords (fun () ->
            vault (Vault.rekey ?new_passphrase:r.new_passphrase) r.passphrase)
    | Totp_add source -> on_records (fun () -> vault Totp_verbs.add source)
    | Totp_list { filter; pull } ->
        on_records (fun () -> vault (Totp_verbs.list ~pull) filter)
    | Totp_code id ->
        on_records (fun () -> vault (Totp_verbs.code ?pull:None) id)
    | Totp_rename r ->
        on_records (fun () ->
            vault
              (Totp_verbs.rename ?issuer:r.issuer ?account:r.account ~id:r.id))
    | Totp_remove id -> on_records (fun () -> vault Totp_verbs.remove id)
    | Totp_import text -> on_records (fun () -> vault Totp_verbs.import text)
    | Totp_export passphrase ->
        on_records (fun () -> vault Totp_verbs.export passphrase)
    | Extension e ->
        on_passwords (fun () ->
            vault (fun ~domain ~engine ~lazy_tree vault ->
                Passwords_verbs.act ~domain ~engine ~lazy_tree vault
                  ~action:e.action e.args))
    | Stat item -> row_or_unnamed t (target t item)
    | List_dir r -> list_dir t r.dir ~after:r.after ~limit:r.limit ~pull:r.pull
    | List_all r -> list_all t ~after:r.after ~limit:r.limit
    | Status ->
        let now = Unix.gettimeofday () in
        let stated = try E.stated_settings () with Fail.E _ -> None in
        let transfer (x : Engine_intf.transfer) : Protocol.transfer =
          let seconds = Float.max 0. (now -. x.started) in
          {
            name = Names.leaf_of x.path;
            rel = x.path;
            bytes = x.bytes;
            size = x.size;
            seconds;
            rate =
              (if seconds > 0. then float_of_int x.bytes /. seconds else 0.);
          }
        in
        let named xs =
          List.filter_map
            (fun (x : Engine_intf.transfer) ->
              if Names.is_reserved x.path then None else Some (transfer x))
            xs
        in
        let downloading = named (E.downloads ()) in
        let uploading = named (E.uploads ()) in
        {
          Protocol.domain = domain_name t;
          read_only = t.domain.domain.read_only;
          paused = E.is_paused ();
          pending_uploads = max (E.pending_uploads ()) (E.pending_changes ());
          pending_downloads = List.length downloading;
          uploading;
          downloading;
          pending_bytes = pending_bytes t now;
          failing = E.failing ();
          subscribers = t.subscribers ();
          unnamed = Atomic.get t.unnamed;
          traffic = t.traffic ();
          mount = Option.bind (t.hooks.frontend ()) (fun f -> f.mount);
          (* 08 §3.3: status never asks the main; the kept statement answers. *)
          extensions =
            Tsync_config.Config.extensions_in_force t.domain.domain stated;
          settings_learned = E.settings_learned ();
          new_machines = Vault.announced t.vault;
          vault_backup_overdue = Vault.backup_overdue t.domain;
        }
    | Stats args ->
        {
          (t.stats args) with
          jobs =
            Option.to_list
              (Option.map (fun j -> j.row ()) (Atomic.get t.running));
        }
    | Stop -> t.stop ()
    | Poll -> Rt.spawn ~name:"poll" E.poll
    | Wake -> E.nudge ()
    | Pause on ->
        let was = E.is_paused () in
        E.set_paused on;
        (* file-provider §6.10: the fetches a host held back while paused. *)
        if was && not on then ignore (publish_event t Recovered);
        E.is_paused ()
    | Retry -> E.rearm ()
    | Share r ->
        let module S =
          Tsync_share.Share.Make ((val Tsync_domain.Domain.context t.domain)) in
        let c =
          S.create ?expires:r.expires ?token:r.token ~site:r.site
            ?member:(Tsync_config.Config.share_member_name t.domain.domain)
            (target t r.item)
        in
        let follow_up () =
          if r.site then
            t.background (fun () -> Tsync_share.Share.publish c.url);
          t.background (fun () ->
              match S.preview c.url with
                | `Made -> ()
                | `Not_made why -> Log.debug "share preview: %s" why
                | exception Fail.E f -> Log.debug "share preview: %s" f.reason)
        in
        (* 05 §4.11: the link is answered before any image is made, and waits
           for its upload without holding the one image made at a time. *)
        Rt.spawn ~name:"share upload" (fun () ->
            try
              S.await_uploaded c.url;
              follow_up ()
            with Stop.Stopping | Rt.Cancelled -> ());
        { Protocol.url = c.url; expires = c.expires }
    | Share_preview s ->
        let module S =
          Tsync_share.Share.Make ((val Tsync_domain.Domain.context t.domain)) in
        S.preview s
    | Share_revoke s ->
        let module S =
          Tsync_share.Share.Make ((val Tsync_domain.Domain.context t.domain)) in
        S.revoke s
    | Setup_link expires ->
        setup_link t.domain expires ~status:(fun () ->
            on_vault (fun () -> vault (Vault.status ~pull:`Never)))
    | Share_clear_cache ->
        let module S =
          Tsync_share.Share.Make ((val Tsync_domain.Domain.context t.domain)) in
        S.clear_cache ()
    | Job r -> run_job t ~send ~narrate:r.narrate r.job
    | Cancel id -> cancel t id
    | Notify_reset -> publish_event t Reset
    | Revert r ->
        let path = target t r.item in
        if E.kind path <> `File then invalid "revert names a file";
        E.revert ?version:r.version path
    | Full_resync ->
        E.stamp_generation ();
        t.hooks.reannounce ()
    | Refresh -> (
        match t.pulls with
          | Some pulls -> Pulls.refresh pulls
          | None ->
              invalid "%s keeps a full tree, which has no refresh"
                (domain_name t))
    | Push_register r -> (
        match (Tsync_domain.Domain.store t.domain).push_register with
          | None -> false
          | Some register ->
              register
                (Yojson.Safe.to_string
                   (`Assoc
                      [
                        ( "client",
                          `String (Tsync_domain.Domain.client_uuid t.domain) );
                        ("token", `String r.token);
                        ("environment", `String r.environment);
                        ("domain", `String r.fp_domain);
                      ])))
    | Cursor -> E.cursor ()
    | Changes_since r -> changes t ~anchor:r.anchor ~limit:r.limit
    | Sync r ->
        let s = E.resync ~full:r.full () in
        {
          Protocol.arrival = s.arrival;
          changed = s.changed;
          committed = s.committed;
          pending = s.pending;
        }
    | Ensure_cached r ->
        let path = target t r.item in
        Transfer.check_dest ~roots:t.dest_roots r.dest;
        refreshed path;
        let (), item =
          fetching path (fun () ->
              serving t path r.dest (fun () -> E.assemble_to path r.dest))
        in
        { Protocol.local_path = r.dest; item }
    | Fetch_range r ->
        let path = target t r.item in
        if r.offset < 0 || r.length <= 0 then
          invalid "offset ≥ 0 and length > 0 are required";
        Transfer.check_dest ~roots:t.dest_roots r.dest;
        refreshed path;
        let length, item =
          serving t path r.dest (fun () ->
              E.fetch_range path r.dest ~off:r.offset ~len:r.length)
        in
        { Protocol.local_path = r.dest; offset = r.offset; length; item }
    | Download_progress item -> (
        let path = target t item in
        match
          List.find_opt
            (fun (x : Engine_intf.transfer) -> x.path = path)
            (E.downloads ())
        with
          | Some x -> Protocol.Active { downloaded = x.bytes; total = x.size }
          | None -> Inactive)
    | Evict item ->
        let path = target t item in
        (* 08 §3.4: the next keep pass would fetch it back. *)
        (match E.kept_above path with
          | Some "" ->
              invalid
                "%s is kept offline with the whole domain; make the domain \
                 online only"
                path
          | Some k ->
              invalid "%s is kept offline with %s; make that folder online only"
                path k
          | None -> ());
        E.unkeep path;
        let succeeded, failed = each_file t path E.evict in
        state_changed t path;
        { Protocol.succeeded; failed }
    | Restore { item; keep = Some k } when k = Float.infinity ->
        if t.pulls <> None then
          invalid "this device cannot keep files offline forever";
        let path = target t item in
        E.keep_offline path;
        (* A staged-only file is kept once it is uploaded; it is counted now. *)
        let files =
          match E.kept_files path with [] -> [path] | files -> files
        in
        let succeeded, failed =
          each_item (List.map (fun p -> `File p) files) E.hold_kept
        in
        state_changed t path;
        { Protocol.succeeded; failed }
    | Restore r ->
        let keep =
          Option.value ~default:Tsync_checkout.Cache.default_pin_keep r.keep
        in
        let path = target t r.item in
        let succeeded, failed =
          match t.pulls with
            | None -> each_file t path (fun p -> E.pin p ~keep)
            | Some pulls ->
                (* android §3.3: a pin holds the views that lead to it. *)
                each_item (pulled_files_under t pulls path) (fun p ->
                    E.pin p ~keep;
                    E.hold_views (Names.parent_of p)
                      ~until:(Unix.gettimeofday () +. keep))
        in
        state_changed t path;
        { Protocol.succeeded; failed }
    | Create r ->
        pull_destination r.at;
        mutate (fun () ->
            let path = destination t r.at in
            occupied t path (fun () -> E.create path ~exclusive:r.exclusive);
            E.close path;
            keys_changed t [path];
            row_or_unnamed t path)
    | Write r ->
        Transfer.check_staging ~roots:t.staging_roots r.staging;
        (match r.at with Child d -> pull_destination d | _ -> ());
        let { path; written; item; aside } =
          mutate (fun () ->
              let path, placed =
                match r.at with
                  | Child d ->
                      let path = destination t d in
                      (* conflict-resolution §7: a creation that never saw the
                         occupant lands beside it. *)
                      if r.aside && E.kind path <> `Absent then
                        (path, E.aside_name path ~is_dir:false)
                      else (path, path)
                  | at ->
                      let p = target t at in
                      if E.kind p <> `File then invalid "write names a file";
                      (p, p)
              in
              let written =
                occupied t placed (fun () ->
                    E.write_whole ?created:r.created placed ~src:r.staging
                      ?base:r.base
                      ~exclusive:(r.exclusive || placed <> path)
                      ())
              in
              keys_changed t (List.sort_uniq compare [path; written]);
              let aside =
                if written = path then None else Some (row_or_unnamed t written)
              in
              { path; written; item = row_or_unnamed t path; aside })
        in
        (* The row is the write's, read under its hold. After a wait it is read
           again for [isUploaded]; a file renamed or removed meanwhile still
           answers for the write that was made. *)
        let item =
          if not r.await then item
          else (
            (* On a stale base the content is a conflicted copy's, and the row
               stays the named file's. *)
            E.await_upload written;
            try row_or_unnamed t path with Fail.E _ -> item)
        in
        { Protocol.size = item.size; times = item.times; item; aside }
    | Set_times r ->
        mutate (fun () ->
            let path = target t r.item in
            E.set_times path ~mtime:r.mtime ?created:r.created ();
            keys_changed t [path];
            row_or_unnamed t path)
    | Mkdir r ->
        pull_destination r.at;
        mutate (fun () ->
            let path = destination t r.at in
            match E.kind path with
              | `File when r.aside ->
                  (* A folder meeting a file lands beside it; meeting a folder,
                     it is that folder (conflict-resolution §7). *)
                  let aside = E.aside_name path ~is_dir:true in
                  occupied t aside (fun () -> E.mkdir aside ~exclusive:true);
                  {
                    Protocol.item = row_or_unnamed t path;
                    aside = Some (row_or_unnamed t aside);
                  }
              | kind ->
                  if r.exclusive || kind <> `Dir then
                    occupied t path (fun () ->
                        E.mkdir path ~exclusive:r.exclusive);
                  { Protocol.item = row_or_unnamed t path; aside = None })
    | Symlink r ->
        pull_destination r.at;
        mutate (fun () ->
            let path = destination t r.at in
            occupied t path (fun () ->
                E.symlink path ~target:r.link_target ~exclusive:r.exclusive);
            row_or_unnamed t path)
    | Rename r ->
        pull_destination r.at;
        mutate (fun () ->
            let src = resolve_ref t.engine r.src in
            let dst = destination t r.at in
            (* conflict-resolution §7: a replace of a version the caller never
               saw, or of an item it saw none of, lands the source beside the
               destination. *)
            let landed =
              match (r.dst_seen, E.kind src, E.kind dst) with
                | Some (`Version b), `File, `File
                  when src <> dst && (not r.noreplace)
                       && (E.stat dst).content_id <> Some b ->
                    E.aside_name dst ~is_dir:false
                | Some `Nothing, kind, (`File | `Dir) when src <> dst ->
                    E.aside_name dst ~is_dir:(kind = `Dir)
                | _ -> dst
            in
            if src <> landed then
              occupied t landed (fun () ->
                  (match (E.kind src, E.kind landed) with
                    | _, `Absent -> ()
                    | `File, `File when not r.noreplace -> ()
                    | _ -> Fail.raise_ Fail.Exists "%s exists" landed);
                  E.rename ~src ~dst:landed ~exclusive:r.noreplace);
            {
              Protocol.item = row_or_unnamed t dst;
              aside =
                (if landed = dst then None else Some (row_or_unnamed t landed));
            })
    | Delete r ->
        mutate (fun () ->
            let path = target t r.item in
            if E.kind path = `Dir then invalid "a folder is removed with rmdir";
            match r.base with
              | Some b when (E.stat path).content_id <> Some b ->
                  (* conflict-resolution §7: a removal that met an edit it never
                     saw removes nothing. *)
                  `Kept
              | _ ->
                  E.delete path;
                  `Deleted)
    | Rmdir item ->
        (* android §3.2 rule 4: what is removed is the subtree the store holds,
           and a folder that cannot be read fails the removal whole. *)
        Option.iter
          (fun pulls ->
            List.iter
              (function `Unread (_, e) -> raise e | `File _ -> ())
              (pulled_files_under t pulls (target t item)))
          t.pulls;
        mutate (fun () ->
            let path = target t item in
            if path = "" then invalid "the root cannot be removed";
            if E.kind path <> `Dir then invalid "not a folder";
            E.remove_tree path)

(* failure-model §8.2: the reply is bounded, the work behind it is not. *)
let bounded f =
  let p = Rt.Promise.create () in
  Rt.spawn ~name:"request" (fun () ->
      ignore
        (Rt.Promise.try_resolve_result p (try Ok (f ()) with e -> Error e)));
  try Rt.with_timeout Ipc.request_deadline (fun () -> Rt.Promise.await p)
  with Rt.Timeout -> Fail.raise_ Fail.Deadline "still in progress; retry"

(* 08 §3.5: the rules every request meets before it acts. *)
let call_with : type a.
    t -> send:(Protocol.line -> unit) -> a Protocol.request -> a =
 fun t ~send req ->
  let (module E : Engine.S) = t.engine in
  if Protocol.mutates req && t.domain.domain.read_only then
    Fail.raise_ Fail.Read_only "%s is read-only" (domain_name t);
  if Protocol.refused_while_paused req && E.is_paused () then
    Fail.raise_ Fail.Paused "%s is paused" (domain_name t);
  (match (t.pulls, req) with
    | Some _, (Full_resync | Sync _) ->
        invalid "%s keeps a pulled tree, which has no %s" (domain_name t)
          (Protocol.action req)
    | _ -> ());
  match req with
    | Ping | Stop -> act t ~send req
    | _ when Protocol.bulk req -> act t ~send req
    | _ -> bounded (fun () -> act t ~send req)

let call t req =
  try call_with t ~send:print_line req
  with Occupied (f, _) -> raise (Fail.E f)

(* 08 §3.8: a bulk success after an [unreachable] answer tells subscribers
   the domain recovered. *)
let note_reachability t ~bulk reply =
  match Ipc.field reply "code" with
    | Some "unreachable" ->
        Option.iter Pulls.note_unreachable t.pulls;
        Atomic.set t.answered_unreachable true
    | Some _ -> ()
    | None ->
        if bulk && Atomic.exchange t.answered_unreachable false then
          ignore (publish_event t Recovered)

let answer t json =
  match Ipc.field json "action" with
    | Some "subscribe" when t.pulls <> None ->
        Ipc.Reply
          (Ipc.failure
             (Fail.make Fail.Invalid
                (domain_name t ^ " keeps a pulled tree, which has no subscribe")))
    | Some "subscribe" ->
        Ipc.Subscribe (domain_name t, Ipc.ok [], [event t "recovered" []])
    | _ -> (
        match Protocol.decode json with
          | Request (Job _ as req) ->
              Ipc.Stream
                (fun send ->
                  match
                    call_with t
                      ~send:
                        (throttled (fun l -> send (Protocol.line_to_json l)))
                      req
                  with
                    | r -> Protocol.encode_reply req r
                    | exception e -> Ipc.failure (Fail.classify e))
          | Request req ->
              let reply =
                match call_with t ~send:print_line req with
                  | r -> Protocol.encode_reply req r
                  | exception Occupied (f, r) -> (
                      match Ipc.failure f with
                        | `Assoc l -> `Assoc (l @ Protocol.item r)
                        | j -> j)
                  | exception e -> Ipc.failure (Fail.classify e)
              in
              note_reachability t ~bulk:(Protocol.bulk req) reply;
              Ipc.Reply reply
          | exception e -> Ipc.Reply (Ipc.failure (Fail.classify e)))

(* android §5 [open]: the file's current version (§3.2 rule 3), held as it is
   now whatever happens to the file. *)
let open_version t ref_ =
  let (module E : Engine.S) = t.engine in
  let path = resolve_ref t.engine ref_ in
  Option.iter (fun p -> Pulls.before_open p path) t.pulls;
  Tsync_checkout.Mirror.await_file_ids E.mirror;
  E.atomically (fun () -> E.retain (resolve_ref t.engine ref_))

let path_of_ref t ref_ = resolve_ref t.engine ref_
let extensions t = Vault.extensions ~domain:t.domain ~engine:t.engine
