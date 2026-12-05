open Tsync_core
open Tsync_remote
open Tsync_checkout

let sweep = 60.
let retry_floor = 2.
let feed_line_ops = 64

module Keys = Map.Make (struct
  type t = Algebra.key

  let compare = Algebra.compare_key
end)

(* The cycle of one domain (spec publication §4): arrive, push, project, and
   the recovery of the records they leave. One runs at a time, under
   [cycle_lock]; local operations and uploads run beside it and meet it under
   the metadata lock. *)
module Make (C : Engine_ctx.S) = struct
  include Uploads.Make (C)
  module P = Projection.Make (C)

  let log = Log_store.create d C.store
  let cycle_lock = Rt.Fmutex.create ()
  let asked = Atomic.make false

  (* Broadcast after every commit and every arrival. *)
  let settled_signal = Rt.Signal.create ()

  type stuck = { n : int; why : [ `Undecodable of string | `Version of int ] }

  let stuck : stuck option Atomic.t = Atomic.make None

  (* The tree head as last read, below 0 until it was. *)
  let tree_head_seen = Atomic.make (-1)

  (* Files whose commit was refused for chunks this client cannot send again
     (publication §4.5): the path, and the content that was refused. Another
     content at the key is pushed like any other. *)
  let damaged : (Algebra.place, string * string) Hashtbl.t = Hashtbl.create 8
  let damaged_m = Mutex.create ()
  let is_damaged p = Mutex.protect damaged_m (fun () -> Hashtbl.mem damaged p)

  let clear_damaged p =
    Mutex.protect damaged_m (fun () -> Hashtbl.remove damaged p)

  let damaged_paths () =
    Mutex.protect damaged_m (fun () ->
        Hashtbl.fold (fun _ (path, _) acc -> path :: acc) damaged [])

  let refused p (m : Manifest.t) =
    Mutex.protect damaged_m (fun () ->
        match Hashtbl.find_opt damaged p with
          | Some (_, identity) -> identity = Log_entry.identity_of m
          | None -> false)

  (* Whether no cycle can commit a pending key as things are: what a caller
     waiting for its commit stops on. *)
  let cannot_commit : Algebra.key -> bool = function
    | `File p -> Atomic.get stuck <> None || is_damaged p
    | `Folder _ -> Atomic.get stuck <> None

  (* The reason the last cycle of the background loop failed, if it did. *)
  let cycle_failing : string option Atomic.t = Atomic.make None
  let null = Algebra.is_null ~equal:same
  let local_file_at p = Option.bind (path_of p) local_file

  let children_of dir parent : Algebra.key list =
    let mirrored =
      List.filter_map
        (fun (c : Mirror.child) ->
          match c.kind with
            | `Dir (Some id) -> Some (`Folder id)
            | `Dir None -> None
            | `File _ -> Some (`File { Algebra.parent; name = c.name }))
        (Mirror.list mirror dir)
    and staged_only =
      List.map
        (fun (p, _) -> `File { Algebra.parent; name = Names.leaf_of p })
        (Staged.edits_in staged dir)
    in
    List.sort_uniq Algebra.compare_key (mirrored @ staged_only)

  let pending_keys () = List.map Algebra.key_of (Sync_state.pending sync_state)

  (* Whether a key occupies a place of a folder in the local tree. *)
  let in_folder id : Algebra.key -> bool = function
    | `File p -> Folder_id.equal p.parent id && local_file_at p <> None
    | `Folder i -> (
        match local_folder i with
          | Some place -> Folder_id.equal place.parent id
          | None -> false)

  (* [L] (conflict-resolution §3), read under the metadata lock. On a lazy
     tree what a folder holds beyond its pending keys belongs to that folder's
     own view (publication §4.11), so it never keeps a removed folder back. *)
  let l_base : Log_entry.value Algebra.base =
    {
      file = local_file_at;
      folder = local_folder;
      folder_at = (fun p -> Option.bind (path_of p) (Mirror.folder_id mirror));
      children =
        (fun id ->
          if C.lazy_tree then
            List.filter (fun k -> in_folder id k) (pending_keys ())
          else (
            match Mirror.key_of_id mirror id with
              | Some dir -> children_of dir id
              | None -> []));
    }

  (* One command per before-value, from [R] to [L]. *)
  let pending () : Log_entry.command list =
    List.map
      (function
        | `File (p, before, _) -> `File (p, before, l_base.file p)
        | `Folder (i, before, _) -> `Folder (i, before, local_folder i))
      (Sync_state.pending sync_state)

  (* [R]: [L] with the given pending commands undone. *)
  let r_of (pending : Log_entry.command list) =
    Algebra.apply (Algebra.of_base l_base)
      (List.map
         (function
           | `File (p, before, _) -> `File (p, None, before)
           | `Folder (i, before, _) -> `Folder (i, None, before))
         pending)

  let aside ~taken ~is_dir name =
    Conflict.free ~client:C.client_name ~is_dir ~taken name

  (* ponytail: a parked folder is a real name of the root for the time of
     one enactment; give the mirror a hidden place if a listing ever shows it. *)
  let park_name id = ".tsync-park-" ^ Folder_id.to_string id

  let resync_generation_path =
    Filename.concat C.data_dir ("resync-" ^ Domain_name.to_string d)

  let watermark_path =
    Filename.concat C.data_dir ("feed-watermark-" ^ Domain_name.to_string d)

  let feed_m = Mutex.create ()

  (* Stamps a new generation and clears the feed watermark (08 §3.6): every
     anchor a frontend holds answers stale. *)
  let stamp_generation () =
    Mutex.protect feed_m (fun () ->
        Fs.durable_replace resync_generation_path
          (Printf.sprintf "%.0f" (Unix.gettimeofday () *. 1000.));
        if Fs.release watermark_path then Fs.fsync_dir C.data_dir)

  let position () = Sync_state.position sync_state

  (* 04 §2.3: the position of a lazy tree's folder, beside its pull marker. *)
  let folder_position_path dir =
    Filename.concat (Mirror.path mirror dir) ".tsync-position"

  let own_position dir =
    Option.bind
      (Fs.read_file_opt (folder_position_path dir))
      (fun s -> int_of_string_opt (String.trim s))

  (* android §3.2: the held folders, learned by one walk and kept by this
     process's writes; a folder moved or removed in the mirror drops them. *)
  type held_folder = {
    id : Folder_id.t option;
    mutable own : int option;
    mutable marker : float option;
  }

  type held_list = {
    folders : (string, held_folder) Hashtbl.t;
    moves : int;  (** [Mirror.folders_moved] when it was walked *)
  }

  let held_m = Mutex.create ()
  let held_list : held_list option ref = ref None

  (* Counts the writes, so a walk that one overlapped is not kept. *)
  let held_writes = ref 0
  let drop_held () = Mutex.protect held_m (fun () -> held_list := None)

  let note_held dir f =
    Mutex.protect held_m (fun () ->
        incr held_writes;
        Option.iter
          (fun l -> Option.iter f (Hashtbl.find_opt l.folders dir))
          !held_list)

  let set_folder_position ?(durable = true) dir n =
    if Fs.is_dir (Mirror.path mirror dir) then (
      (if durable then Fs.durable_replace else Fs.replace_unsynced)
        (folder_position_path dir) (Key.entry_number n);
      note_held dir (fun h -> h.own <- Some n))

  let pulled_name = ".tsync-pulled"
  let pulled_marker dir = Filename.concat (Mirror.path mirror dir) pulled_name

  let mark_pulled ?(sync = true) dir =
    let text = Printf.sprintf "%.0f" (Unix.gettimeofday () *. 1000.) in
    let ms = float_of_string text in
    (if sync then Fs.replace else Fs.replace_unsynced) (pulled_marker dir) text;
    Mutex.protect held_m (fun () ->
        incr held_writes;
        Option.iter
          (fun l ->
            match Hashtbl.find_opt l.folders dir with
              | Some h -> h.marker <- Some ms
              | None ->
                  Hashtbl.replace l.folders dir
                    {
                      id = Mirror.folder_id mirror dir;
                      own = own_position dir;
                      marker = Some ms;
                    })
          !held_list)

  let marker_ms dir =
    Option.bind
      (Fs.read_file_opt (pulled_marker dir))
      (fun s -> float_of_string_opt (String.trim s))

  type pass_record = { entry : int; start : float }

  (* 04 §2.3: the last pass's record, read once; this process writes it. *)
  let pass_record_path = Filename.concat (Mirror.path mirror "") ".tsync-pass"

  let pass_record =
    Atomic.make
      (match
         Option.map
           (fun s -> String.split_on_char ' ' (String.trim s))
           (Fs.read_file_opt pass_record_path)
       with
        | Some [entry; start] -> (
            match (int_of_string_opt entry, float_of_string_opt start) with
              | Some entry, Some start -> Some { entry; start }
              | _ -> None)
        | _ -> None)

  let write_pass_record r =
    Fs.replace_unsynced pass_record_path
      (Printf.sprintf "%s %.0f" (Key.entry_number r.entry) r.start);
    Atomic.set pass_record (Some r)

  let position_of ~own ~marker =
    match (own, marker, Atomic.get pass_record) with
      | Some own, Some marker, Some r when r.entry > own && marker <= r.start ->
          Some r.entry
      | own, _, _ -> own

  let folder_position dir =
    position_of ~own:(own_position dir) ~marker:(marker_ms dir)

  let pulled_ms dir =
    match (marker_ms dir, Atomic.get pass_record) with
      | Some marker, Some r when marker <= r.start -> Some r.start
      | marker, _ -> marker

  (* Every item under a folder, as it would be reported if it had just arrived:
     a host that drops a removed folder's subtree learns it again. *)
  let announce dir =
    let rec walk dir =
      List.concat_map
        (fun (c : Mirror.child) ->
          let path = Names.join dir c.name in
          match c.kind with
            | `Dir id -> (Op.Mkdir { path; id }, None) :: walk path
            | `File m ->
                [(Op.Put { path; size = m.size }, Mirror.file_id mirror path)])
        (Mirror.list mirror dir)
    in
    let staged_only =
      List.filter_map
        (fun (path, _) ->
          if kind path = `File && Mirror.manifest mirror path = None then
            Some
              (Op.Put { path; size = size_of path }, Mirror.file_id mirror path)
          else None)
        (Staged.edits_under staged dir)
    in
    walk dir @ staged_only

  let move_file ~src ~dst =
    let size = size_of src in
    repost_moved (rename_local ~src ~dst ~is_dir:false);
    [
      ( Op.Rename { dst; src; is_dir = false; size = Some size; id = None },
        Mirror.file_id mirror dst );
    ]

  (* The paths an arrival's steps take away. *)
  let leaving (steps : Sync_state.step list) =
    List.concat_map
      (function
        | Sync_state.File (p, None) | Move (p, _) -> Option.to_list (path_of p)
        | Folder (i, _) -> Option.to_list (Mirror.key_of_id mirror i)
        | Reidentify _ | File (_, Some _) -> [])
      steps

  (* The paths an arrival's steps place: with the local tree, the names [N]
     holds. *)
  let placements (steps : Sync_state.step list) =
    List.concat_map
      (function
        | Sync_state.File (p, Some _) | Move (_, p) ->
            Option.to_list (path_of p)
        | Folder (i, Some place) when place.name <> park_name i ->
            Option.to_list (path_of place)
        | _ -> [])
      steps

  (* conflict-resolution §5: free in [N] and clashing with nothing. [same]: a
     name already holding this item, which a replay reuses. *)
  let clash_path ?(same = fun _ -> false) ~placed ~is_dir path =
    let parent = Names.parent_of path in
    Names.join parent
      (Conflict.free_clash ~is_dir
         ~taken:(fun leaf ->
           let q = Names.join parent leaf in
           (kind q <> `Absent || clash_of q <> None || List.mem q placed)
           && not (same q))
         (Names.leaf_of path))

  let file_aside ~placed path (m : Manifest.t) =
    let same q =
      match Mirror.manifest mirror q with
        | Some held -> Manifest.content_id held = Manifest.content_id m
        | None -> false
    in
    clash_path ~same ~placed ~is_dir:false path

  (* conflict-resolution §4.1, a name clash: the main's value is kept at its
     clash name as this client's change, and the key stays empty here, with the
     main's value as its before-value. *)
  let divert_file diverted ~placed (p : Algebra.place) path (m : Manifest.t)
      held =
    let dst = file_aside ~placed path m in
    Log.warn "%s: the filesystem takes it for %S; kept as %s" path held dst;
    Mirror.write_file ~durable:false mirror dst m;
    let fid = Mirror.ensure_file_id ~durable:false mirror dst in
    diverted :=
      (`File p, Sync_state.Before_file (Some (Log_entry.Known m)))
      :: (`File { p with name = Names.leaf_of dst }, Sync_state.Before_file None)
      :: !diverted;
    [(Op.Put { path = dst; size = m.size }, Some fid)]

  (* conflict-resolution §4.1: the least name of a clash keeps it, whatever
     order the arrival placed the clash in. [Algebra.order] may place a greater
     name first when the folder appears in the same arrival, so the least one
     moves it to its clash name on arrival, as the pre-pass would have.
     ponytail: the clash name is not among the arrival's key locks, as a
     clash between two of its own placements is not known when it is decided. *)
  let greater_placed ~placed path held =
    String.compare (Names.leaf_of path) held < 0
    && List.mem (Names.join (Names.parent_of path) held) placed

  let yield_placed diverted ~placed (p : Algebra.place) path held =
    let holder = Names.join (Names.parent_of path) held in
    let is_dir = kind holder = `Dir in
    let aside = clash_path ~placed ~is_dir holder in
    Log.warn "%s: the filesystem takes it for %s; %s moved to %s" path held
      holder aside;
    let held_place = { p with name = held } in
    if is_dir then (
      match Mirror.folder_id mirror holder with
        | Some id ->
            diverted :=
              (`Folder id, Sync_state.Before_folder (Some held_place))
              :: !diverted;
            repost_moved (rename_local ~src:holder ~dst:aside ~is_dir:true);
            forget_dirs ();
            [
              ( Op.Rename
                  {
                    dst = aside;
                    src = holder;
                    is_dir = true;
                    size = None;
                    id = Some id;
                  },
                None );
            ]
        | None -> [])
    else (
      match Mirror.manifest mirror holder with
        | Some m ->
            diverted :=
              ( `File held_place,
                Sync_state.Before_file (Some (Log_entry.Known m)) )
              :: ( `File { p with name = Names.leaf_of aside },
                   Sync_state.Before_file None )
              :: !diverted;
            move_file ~src:holder ~dst:aside
        | None -> [])

  (* The keys a held name's move to its clash name writes. *)
  let aside_keys ~holder ~aside =
    holder :: aside
    ::
    (if kind holder = `Dir then List.map fst (Staged.edits_under staged holder)
     else [])

  (* A held name moves to its clash name as a local change; a folder with no
     id here cannot. *)
  let move_aside_held ~holder ~aside =
    if kind holder = `Dir then (
      let id = require_id holder in
      note_folder id;
      repost_moved (rename_local ~src:holder ~dst:aside ~is_dir:true);
      settle_folder id)
    else move_file_held ~src:holder ~dst:aside

  let move_aside ~extra ~holder ~aside =
    with_keys
      (extra @ aside_keys ~holder ~aside)
      (fun () -> move_aside_held ~holder ~aside)

  (* A name the decision preceded, kept by its holder: [Some (holder, aside)]. *)
  let held_clash ~placed path =
    match clash_of path with
      | Some held when String.compare (Names.leaf_of path) held < 0 ->
          let holder = Names.join (Names.parent_of path) held in
          Some (holder, clash_path ~placed ~is_dir:(kind holder = `Dir) holder)
      | _ -> None

  (* A greater name made here after the pre-pass, by a local write the folder's
     name lock let through before the arrival took it, moves aside as the
     pre-pass would have moved it.

     [locked] are the arrival's key locks, which [paths_of] chose before earlier
     steps could change the clash name or a folder's staged edits. *)
  let yield_held ~locked ~placed path held_name =
    match held_clash ~placed path with
      | Some (holder, aside) ->
          Log.warn "%s: the filesystem takes it for %s; %s moved to %s" path
            held_name holder aside;
          with_keys
            (List.filter
               (fun k -> not (List.mem k locked))
               (aside_keys ~holder ~aside))
            (fun () -> move_aside_held ~holder ~aside)
      | None -> ()

  (* An edit staged after an arrival's decision was recorded, which only a
     record completed later can meet: it is kept beside the main's value, with
     the entry it inherits from. *)
  let keep_aside path =
    let dst = aside_name path ~is_dir:false in
    begin_change dst;
    move_file ~src:path ~dst

  (* conflict-resolution §4, one step: idempotent, under the metadata lock and
     the key locks of the files it names.

     [placed]: the paths the arrival places, as they resolve now; a folder it
     creates gives its contents a path only once it is there. *)
  let apply_step ?(recovered = false) ~locked ~placed parked diverted :
      Sync_state.step -> (Op.t * string option) list =
    let late path = recovered && Staged.edit staged path <> None in
    let place_file path m =
      let aside = if late path then keep_aside path else [] in
      (match Staged.edit staged path with
        | Some { state = Uploaded mine; _ }
          when Log_entry.identity_of mine = Log_entry.identity_of m ->
            (* The same bytes: its bodies become the cache's. *)
            promote_held path
        | Some _ ->
            ignore (discard_edit path);
            cancel_upload path
        | None -> ());
      end_lineage path;
      Mirror.write_file ~durable:false mirror path m;
      let fid = Mirror.ensure_file_id ~durable:false mirror path in
      aside @ [(Op.Put { path; size = m.size }, Some fid)]
    in
    function
    | Reidentify (i, j) -> (
        (* A replay finds the folder under [j] and does each part again. *)
        let reidentify here =
          forget_dirs ();
          drop_held ();
          (* publication §4.11: the main's folder has no view here. *)
          List.iter Fs.unlink_quiet
            [pulled_marker here; folder_position_path here];
          (* An upload record names its file by key (04 §2.8). *)
          let moved = Staged.edits_under staged here in
          List.iter (fun (path, _) -> supersede path) moved;
          ignore
            (Mirror.record_folder ~durable:false ~on_other:`Replace mirror here
               j);
          (* A subfolder's reverse entry names its parent by id. *)
          List.iter
            (fun (c : Mirror.child) ->
              match c.kind with
                | `Dir (Some id) ->
                    ignore
                      (Mirror.record_folder ~durable:false mirror
                         (Names.join here c.name) id)
                | `Dir None | `File _ -> ())
            (Mirror.list mirror here);
          repost_moved moved
        in
        match (Mirror.key_of_id mirror i, Mirror.key_of_id mirror j) with
          | Some here, _ ->
              reidentify here;
              (Op.Rmdir { path = here; id = Some i }, None)
              :: (Op.Mkdir { path = here; id = Some j }, None)
              :: announce here
          | None, Some here when recovered ->
              reidentify here;
              []
          | _ -> [])
    | Move (src, dst) -> (
        match (path_of src, path_of dst) with
          | Some s, Some d
            when kind s = `File && clash_of ~moving_from:s d <> None -> (
              (* A move the main made onto a name clash keeps its file at the
                 clash name, as a divert does. *)
                match Mirror.manifest mirror s with
                | Some m ->
                    let aside = file_aside ~placed:(placed ()) d m in
                    Log.warn "%s: the filesystem takes it for %s; kept as %s" d
                      (Option.value ~default:"" (clash_of ~moving_from:s d))
                      aside;
                    diverted :=
                      ( `File dst,
                        Sync_state.Before_file (Some (Log_entry.Known m)) )
                      :: ( `File { dst with name = Names.leaf_of aside },
                           Sync_state.Before_file None )
                      :: !diverted;
                    move_file ~src:s ~dst:aside
                | None -> [])
          | Some s, Some d when kind s = `File && kind d = `Absent ->
              move_file ~src:s ~dst:d
          | _ -> [])
    | File (p, Some m) -> (
        match path_of p with
          | None -> []
          | Some path -> (
              match clash_of path with
                | Some held when greater_placed ~placed:(placed ()) path held ->
                    let yielded =
                      yield_placed diverted ~placed:(placed ()) p path held
                    in
                    yielded @ place_file path m
                | Some held when String.compare (Names.leaf_of path) held < 0 ->
                    yield_held ~locked ~placed:(placed ()) path held;
                    place_file path m
                | Some held ->
                    divert_file diverted ~placed:(placed ()) p path m held
                | None -> place_file path m))
    | File (p, None) -> (
        match path_of p with
          | Some path when late path -> keep_aside path
          | Some path when kind path = `File ->
              let fid = Mirror.file_id mirror path in
              ignore (discard_edit path);
              remove_local_file path;
              [(Op.Delete path, fid)]
          | _ -> [])
    | Folder (i, Some place) -> (
        forget_dirs ();
        match path_of place with
          | None -> (
              (* A lazy tree does not hold the folder it moved into. *)
                match Mirror.key_of_id mirror i with
                | Some here when Staged.edits_under staged here = [] ->
                    Mirror.remove_folder mirror here;
                    [(Op.Rmdir { path = here; id = Some i }, None)]
                | _ -> [])
          | Some target -> (
              (* A case-only move reaches the folder itself, done in place. *)
              let moving_from = Mirror.key_of_id mirror i in
              let yielded, target =
                match clash_of ?moving_from target with
                  | Some held
                    when place.name <> park_name i
                         && greater_placed ~placed:(placed ()) target held ->
                      ( yield_placed diverted ~placed:(placed ()) place target
                          held,
                        target )
                  | Some held when place.name <> park_name i ->
                      let same q = Mirror.key_of_id mirror i = Some q in
                      let aside =
                        clash_path ~same ~placed:(placed ()) ~is_dir:true target
                      in
                      Log.warn "%s: the filesystem takes it for %S; kept as %s"
                        target held aside;
                      diverted :=
                        (`Folder i, Sync_state.Before_folder (Some place))
                        :: !diverted;
                      ([], aside)
                  | _ -> ([], target)
              in
              yielded
              @
                match Mirror.key_of_id mirror i with
                | Some here when here = target -> []
                | Some here ->
                    repost_moved
                      (rename_local ~src:here ~dst:target ~is_dir:true);
                    if place.name = park_name i then (
                      Hashtbl.replace parked i here;
                      [])
                    else (
                      let src =
                        Option.value ~default:here (Hashtbl.find_opt parked i)
                      in
                      [
                        ( Op.Rename
                            {
                              dst = target;
                              src;
                              is_dir = true;
                              size = None;
                              id = Some i;
                            },
                          None );
                      ])
                | None ->
                    ignore (Mirror.record_folder ~durable:false mirror target i);
                    [(Op.Mkdir { path = target; id = Some i }, None)]))
    | Folder (i, None) -> (
        forget_dirs ();
        match Mirror.key_of_id mirror i with
          | Some here ->
              Mirror.remove_folder mirror here;
              [(Op.Rmdir { path = here; id = Some i }, None)]
          | None -> [])

  let rec lines = function
    | [] -> []
    | ops -> List.take feed_line_ops ops :: lines (List.drop feed_line_ops ops)

  (* publication §4.4 and §4.8 step 2: every part idempotent. A record that
     recovery completes cannot tell which of its feed lines it had appended,
     so it invalidates the feed's anchors instead. *)
  let run_arrival ?(recovered = false) ~locked (a : Sync_state.arrival) =
    let parked = Hashtbl.create 2 and diverted = ref [] in
    (* Resolving every step caches the folders this arrival has not made yet
       as absent, which the steps that make them do not undo. *)
    let placed () =
      let paths = placements a.steps in
      forget_dirs ();
      paths
    in
    let ops =
      List.concat_map
        (apply_step ~recovered ~locked ~placed parked diverted)
        a.steps
    in
    if a.steps <> [] then Fs.syncfs (Mirror.root mirror);
    (* 04 §4.7: before its before-value goes, and under the record. *)
    List.iter
      (function
        | `File p, Sync_state.Drop ->
            Option.iter
              (fun path ->
                match Staged.edit staged path with
                  | Some { state = Uploaded _; _ } -> promote_held path
                  | _ -> ())
              (path_of p)
        | _ -> ())
      a.before;
    Sync_state.drop_many sync_state
      (List.filter_map
         (fun ((key : Algebra.key), (settled : Sync_state.settled)) ->
           match (key, settled) with
             | _, Drop -> Some key
             | `File p, Before_file v ->
                 if Sync_state.before_file sync_state p <> Some v then
                   Sync_state.set_file sync_state p v;
                 None
             | `Folder i, Before_folder v ->
                 if Sync_state.before_folder sync_state i <> Some v then
                   Sync_state.set_folder sync_state i v;
                 None
             | _ -> None)
         a.before);
    (* After the main's values: a key set aside for a name clash differs from
       the main, and its before-value says so. *)
    List.iter
      (fun ((key : Algebra.key), (settled : Sync_state.settled)) ->
        match (key, settled) with
          | `File p, Before_file v -> Sync_state.set_file sync_state p v
          | `Folder i, Before_folder v -> Sync_state.set_folder sync_state i v
          | _ -> ())
      !diverted;
    (match (a.view, a.head) with
      | _, None -> ()
      | None, Some head -> Sync_state.set_position sync_state head
      | Some id, Some head ->
          Option.iter
            (fun dir -> set_folder_position dir head)
            (Mirror.key_of_id mirror id));
    if recovered then stamp_generation ()
    else
      List.iter
        (fun line ->
          let fids =
            List.concat
              (List.mapi
                 (fun i (_, fid) ->
                   match fid with Some f -> [(i, f)] | None -> [])
                 line)
          in
          feed ~fids (List.map fst line))
        (lines ops);
    Sync_state.clear_arrival sync_state;
    List.concat_map (fun (op, _) -> Op.paths op) ops

  let removals_last : Log_entry.command list -> Log_entry.command list =
    List.stable_sort (fun a b ->
        let rank : Log_entry.command -> int = function
          | `File (_, _, None) | `Folder (_, _, None) -> 1
          | _ -> 0
        in
        compare (rank a) (rank b))

  (* conflict-resolution §4.3: a file key's removal before every placement, so
     a filesystem that takes two names for one meets only the clashes [N]
     holds; placements by name, so a clash's least name is placed first; a
     folder's removal last, once it is empty. *)
  let enactment_order : Log_entry.command list -> Log_entry.command list =
    List.stable_sort (fun a b ->
        let rank : Log_entry.command -> int * string = function
          | `File (_, _, None) -> (0, "")
          | `File ((p : Algebra.place), _, Some _) -> (1, p.name)
          | `Folder (_, _, Some (p : Algebra.place)) -> (1, p.name)
          | `Folder (_, _, None) -> (2, "")
        in
        compare (rank a) (rank b))

  (* conflict-resolution §4.3: a file placed where the filesystem holds a name
     this arrival moves or removes waits until that name has left. *)
  let defer_clashing (steps : Sync_state.step list) =
    let leaving = leaving steps in
    let waits : Sync_state.step -> bool = function
      | File (p, Some _) | Move (_, p) -> (
          match path_of p with
            | Some path -> (
                match clash_of path with
                  | Some held ->
                      List.mem (Names.join (Names.parent_of path) held) leaving
                  | None -> false)
            | None -> false)
      | _ -> false
    in
    let later, now = List.partition waits steps in
    now @ later

  (* The removals of unedited files by content identity, each in the order of
     [ordered]. *)
  let removals_by_identity ~unedited ordered =
    let removed = Hashtbl.create 16 in
    List.iter
      (function
        | i, `Set (`File (p, Some (Log_entry.Known m), None)) when unedited p ->
            let identity = Log_entry.identity_of m in
            let queue =
              match Hashtbl.find_opt removed identity with
                | Some queue -> queue
                | None ->
                    let queue = Queue.create () in
                    Hashtbl.add removed identity queue;
                    queue
            in
            Queue.add (i, p) queue
        | _ -> ())
      ordered;
    removed

  (* The steps that take [L] to [N]: folders merged into another re-identified
     first, then files moved aside, to names free in both, then the rest in an
     order Theorem 3 allows; with them, the places [N] gives a value that is no
     manifest.

     Only a decision under those places' key locks may call that corrupt,
     since a write stages under its key's lock alone and [L] is read key by key. *)
  let steps_of (merged : Log_entry.value Algebra.merged) =
    let start = Algebra.file merged.start in
    let targets = List.map snd merged.asides in
    let rest =
      List.filter
        (function `File (p, _, _) -> not (List.mem p targets) | _ -> true)
        merged.local
    in
    let moved =
      Algebra.apply merged.start
        (List.concat_map
           (fun (src, dst) ->
             [`File (src, None, None); `File (dst, None, start src)])
           merged.asides)
    in
    let ordered =
      List.mapi
        (fun i step -> (i, step))
        (Algebra.order ~temp:park_name moved (enactment_order rest))
    in
    (* conflict-resolution §4.1, a move the main made: a removal of an
       unedited file paired with a creation of the same content, enacted at
       the creation. *)
    let unedited p =
      match path_of p with
        | Some path -> Staged.edit staged path = None
        | None -> false
    in
    let removed = removals_by_identity ~unedited ordered in
    let used = Hashtbl.create 16 in
    let rec unused_removal queue =
      match Queue.take_opt queue with
        | Some (_, src) when Hashtbl.mem used src -> unused_removal queue
        | found -> found
    in
    let moves =
      List.fold_left
        (fun moves -> function
          | j, `Set (`File (dst, None, Some (Log_entry.Known m))) -> (
              match
                Option.bind
                  (Hashtbl.find_opt removed (Log_entry.identity_of m))
                  unused_removal
              with
                | Some (i, src) ->
                    Hashtbl.replace used src ();
                    (j, i, src, dst) :: moves
                | None -> moves)
          | _ -> moves)
        [] ordered
    in
    let move_at = Hashtbl.create 16
    and moved_from = Hashtbl.create 16
    and moved_to = Hashtbl.create 16 in
    List.iter
      (fun ((j, i, (src : Algebra.place), (dst : Algebra.place)) as move) ->
        (* A move within one folder frees its name with the removals
           (conflict-resolution §4.3); another waits for its creation's place
           in the order. *)
        let k = if Folder_id.equal src.parent dst.parent then i else j in
        Hashtbl.replace move_at k move;
        Hashtbl.replace moved_from src ();
        Hashtbl.replace moved_to dst ())
      moves;
    let unmanifested = ref [] in
    let steps =
      List.map (fun (i, j) -> Sync_state.Reidentify (i, j)) merged.merged_into
      @ List.map (fun (src, dst) -> Sync_state.Move (src, dst)) merged.asides
      @ List.filter_map
          (fun (k, step) ->
            match (Hashtbl.find_opt move_at k, step) with
              | Some (_, _, src, dst), _ -> Some (Sync_state.Move (src, dst))
              | None, `Set (`File (p, _, None)) ->
                  if Hashtbl.mem moved_from p then None
                  else Some (Sync_state.File (p, None))
              | None, `Set (`File (p, _, Some _)) when Hashtbl.mem moved_to p ->
                  None
              | None, `Set (`File (p, _, Some (Log_entry.Known m))) ->
                  Some (File (p, Some m))
              | None, `Set (`File (p, _, Some _)) ->
                  unmanifested := p :: !unmanifested;
                  None
              | None, `Set (`Folder (i, _, place)) -> Some (Folder (i, place))
              | None, `Park (i, _, place) -> Some (Folder (i, Some place)))
          ordered
    in
    (defer_clashing steps, List.rev !unmanifested)

  (* publication §4.4, "Only the keys fetched": a key the entries do not name
     and the merge leaves as it is keeps its before-value, which a local
     operation in progress may have just recorded. *)
  let settled_of ~(theirs : Log_entry.command list)
      (merged : Log_entry.value Algebra.merged) =
    let merged_folder i =
      List.exists
        (fun (a, b) -> Folder_id.equal i a || Folder_id.equal i b)
        merged.merged_into
    in
    let keys = Hashtbl.create 64 in
    List.iter
      (fun c -> Hashtbl.replace keys (Algebra.key_of c) ())
      (theirs @ merged.local);
    List.iter
      (fun c ->
        match Algebra.key_of c with
          | (`File { Algebra.parent = i; _ } | `Folder i) as k
            when merged_folder i ->
              Hashtbl.replace keys k ()
          | _ -> ())
      merged.pending;
    List.filter_map
      (fun (c : Log_entry.command) ->
        let key = Algebra.key_of c in
        if not (Hashtbl.mem keys key) then None
        else
          Some
            ( key,
              if null c then Sync_state.Drop
              else (
                match c with
                  | `File (_, m, _) -> Before_file m
                  | `Folder (_, m, _) -> Before_folder m) ))
      merged.pending

  (* Every local path whose key lock an enactment needs: the file keys it
     changes or settles and the staged keys under the folders it moves. *)
  let paths_of (a : Sync_state.arrival) =
    (* A key of a folder re-identified by this arrival is found under the id
       its local folder still has. *)
    let renamed =
      List.filter_map
        (function Sync_state.Reidentify (i, j) -> Some (j, i) | _ -> None)
        a.steps
    in
    let path_of (p : Algebra.place) =
      match path_of p with
        | Some _ as found -> found
        | None -> (
            match List.assoc_opt p.parent renamed with
              | Some i -> path_of { p with parent = i }
              | None -> None)
    in
    (* The name a clash sets the main's file aside at is written too. *)
    let placed = placements a.steps in
    let aside path m =
      match clash_of path with
        | Some _ -> [file_aside ~placed path m]
        | None -> []
    in
    List.sort_uniq String.compare
      (List.concat_map
         (fun (step : Sync_state.step) ->
           match step with
             | Reidentify (i, _) -> (
                 match Mirror.key_of_id mirror i with
                   | Some dir -> List.map fst (Staged.edits_under staged dir)
                   | None -> [])
             | Move (src, dst) -> (
                 List.filter_map path_of [src; dst]
                 @
                   match (path_of src, path_of dst) with
                   | Some s, Some d when clash_of ~moving_from:s d <> None -> (
                       match Mirror.manifest mirror s with
                         | Some m -> aside d m
                         | None -> [])
                   | _ -> [])
             | File (p, Some m) -> (
                 match path_of p with
                   | Some path -> (
                       (path :: aside path m)
                       @
                         match held_clash ~placed path with
                         | Some (holder, aside) -> aside_keys ~holder ~aside
                         | None -> [])
                   | None -> [])
             | File (p, None) -> Option.to_list (path_of p)
             | Folder (i, _) -> (
                 match Mirror.key_of_id mirror i with
                   | Some dir -> List.map fst (Staged.edits_under staged dir)
                   | None -> []))
         a.steps
      @ List.concat_map
          (function `File p, _ -> Option.to_list (path_of p) | _ -> [])
          a.before
      @ List.filter_map
          (function
            | Sync_state.File (p, Some _) | Move (_, p) ->
                Option.map names_lock (path_of p)
            | Folder (_, Some place) -> Option.map names_lock (path_of place)
            | _ -> None)
          a.steps)

  let describe_clash (merged : Log_entry.value Algebra.merged) =
    let key : Algebra.key -> string = function
      | `File p -> Folder_id.to_string p.parent ^ "/" ^ p.name
      | `Folder i -> Folder_id.to_string i
    in
    if merged.asides <> [] || merged.restored <> [] || merged.merged_into <> []
    then
      Log.info
        "%s: merge clashed on %s; %d kept aside, %d folders restored, %d \
         merged into another"
        (Domain_name.to_string d)
        (String.concat ", "
           (List.filter_map
              (fun c -> if null c then None else Some (key (Algebra.key_of c)))
              merged.pending))
        (List.length merged.asides)
        (List.length merged.restored)
        (List.length merged.merged_into)

  (* Whether a command is on a key of a folder's view (publication §4.11): a
     file key under it, or a folder key whose place is or was in it. *)
  let concerns id : Log_entry.command -> bool =
    let inside = function
      | Some (place : Algebra.place) -> Folder_id.equal place.parent id
      | None -> false
    in
    function
    | `File (p, _, _) -> Folder_id.equal p.parent id
    | `Folder (_, before, after) -> inside before || inside after

  (* conflict-resolution §4.1: a clash's least name keeps it. A held key whose
     name a placement of [N] precedes moves to its clash name first, as this
     client's change, so two clients whose filesystems agree make the same
     change. Whether one moved. *)
  let yield_clashes (steps : Sync_state.step list) =
    let target : Sync_state.step -> string option = function
      | File (p, Some _) | Move (_, p) -> path_of p
      | Folder (i, Some place) when place.name <> park_name i -> path_of place
      | _ -> None
    in
    let placed = placements steps in
    (* A holder the arrival removes or moves away is no clash of [N]. *)
    let leaving = leaving steps in
    List.exists
      (fun step ->
        match target step with
          | None -> false
          | Some path -> (
              let holder held = Names.join (Names.parent_of path) held in
              match clash_of path with
                | Some held
                  when String.compare (Names.leaf_of path) held < 0
                       && not (List.mem (holder held) leaving) ->
                    let holder = Names.join (Names.parent_of path) held in
                    let is_dir = kind holder = `Dir in
                    let aside = clash_path ~placed ~is_dir holder in
                    Log.warn
                      "%s: the filesystem takes it for %s; %s moved to %s" path
                      held holder aside;
                    move_aside ~extra:[names_lock aside] ~holder ~aside;
                    true
                | _ -> false))
      steps

  (* publication §4.4 from the merge on. The decision is taken again with the
     key locks held, since a write may stage an edit under its key lock alone
     (conflict-resolution §4.1). *)
  let merge_and_enact ?view ~head (theirs : Log_entry.command list) =
    let before () =
      match view with
        | None -> pending ()
        | Some id -> List.filter (concerns id) (pending ())
    in
    let decide () =
      Algebra.merge ~equal:same ~alike:Log_entry.alike ~join:Log_entry.join
        ~aside ~l:l_base ~before:(before ()) ~theirs ()
    in
    let arrival_of merged =
      let steps, unmanifested = steps_of merged in
      ( { Sync_state.head; view; steps; before = settled_of ~theirs merged },
        unmanifested )
    in
    let need_of ((arrival : Sync_state.arrival), unmanifested) =
      paths_of
        {
          arrival with
          steps =
            List.map (fun p -> Sync_state.File (p, None)) unmanifested
            @ arrival.steps;
        }
    in
    let rec attempt paths rounds =
      let outcome =
        with_keys paths (fun () ->
            let merged = decide () in
            let ((arrival, unmanifested) as decided) = arrival_of merged in
            let need = need_of decided in
            let held = Hashtbl.create (List.length paths) in
            List.iter (fun p -> Hashtbl.replace held p ()) paths;
            if List.for_all (Hashtbl.mem held) need then (
              List.iter
                (fun (p : Algebra.place) ->
                  Fail.corrupt
                    "%s: a merge installs a value that is no manifest" p.name)
                unmanifested;
              describe_clash merged;
              Sync_state.set_arrival sync_state arrival;
              `Done (run_arrival ~locked:paths arrival))
            else `Again need)
      in
      match outcome with
        | `Done changed -> changed
        | `Again _ when rounds = 0 ->
            Fail.raise_ Fail.Link
              "the local tree kept changing under an arrival"
        | `Again need -> attempt need (rounds - 1)
    in
    (* The decision no clash yields to is the first guess at the key locks;
       [attempt] takes it again under them. *)
    let rec yield_all rounds =
      match arrival_of (decide ()) with
        | arrival, [] when rounds > 0 && yield_clashes arrival.steps ->
            yield_all (rounds - 1)
        | decided -> decided
    in
    let touched =
      with_meta (fun () ->
          let decided = yield_all 64 in
          keeping_dirs (fun () -> attempt (need_of decided) 8))
    in
    Rt.Signal.broadcast settled_signal;
    changed touched;
    List.length touched

  let theirs_of = Log_store.last_commands

  (* publication §4.3. With [max], at most that many entries: a full answer
     may have more after it. *)
  let fetch ?max h =
    let left acc = Option.map (fun m -> m - List.length acc) max in
    let read n acc = Log_store.read_entries ?max:(left acc) log n in
    let rec go n acc =
      if left acc = Some 0 then `Entries acc else got n acc (read n acc) None
    and got n acc more early_head =
      match more with
        | _ :: _ -> go (n + List.length more) (acc @ more)
        | [] ->
            let t =
              match early_head with
                | Some t -> t
                | None -> Log_store.tree_head log
            in
            Atomic.set tree_head_seen t;
            if t < n then `Entries acc
            else if Log_store.read_entry log n <> None then go n acc
            else `Pruned
    in
    (* publication §4.3: the tree head a miss at h + 1 needs, read with it. *)
    let n = h + 1 in
    if left [] = Some 0 then `Entries []
    else (
      (* A failed early read is not the fetch's: the head is read again after
         a miss. *)
      let more, t =
        Rt.both
          (fun () -> read n [])
          (fun () ->
            try Some (Log_store.tree_head log)
            with e when not (Rt.is_cancelled e) -> None)
      in
      got n [] more t)

  let unfollowable (e : Log_store.entry) =
    match e.read with
      | Undecodable why -> Some { n = e.n; why = `Undecodable why }
      | Later_version v -> Some { n = e.n; why = `Version v }
      | Entry _ | Void -> None

  (* Every key of the local tree: one walk of the mirror, and the staged edits
     read once. *)
  let local_keys () : Algebra.key list =
    let rec walk dir parent acc =
      List.fold_left
        (fun acc (c : Mirror.child) ->
          match c.kind with
            | `File _ -> `File { Algebra.parent; name = c.name } :: acc
            | `Dir (Some id) ->
                walk (Names.join dir c.name) id (`Folder id :: acc)
            | `Dir None -> acc)
        acc (Mirror.list mirror dir)
    in
    walk "" Folder_id.root []
    @ List.filter_map
        (fun (path, _) -> Option.map (fun p -> `File p) (place_opt path))
        (Staged.edits staged)

  (* What a state read gives: the head it reached, the commands from [R] to
     [M], and the files and folders counted. *)
  type state = {
    head : int;
    theirs : Log_entry.command list;
    read : [ `Entries of int | `State of int * int ];
  }

  (* publication §4.7: the tree as its records say, then every entry above
     the tree head replayed over it. Only the keys where [M] differs from [R]
     are kept, with every key of [R] that the main lacks. *)
  let rec state_read ?(narrate = Narrate.none) () : state =
    let t = Log_store.tree_head log in
    let seen = Hashtbl.create 4096 in
    let dirs = Hashtbl.create 256 in
    let dir_of id =
      match Hashtbl.find_opt dirs id with
        | Some dir -> dir
        | None ->
            let dir = Mirror.key_of_id mirror id in
            Hashtbl.replace dirs id dir;
            dir
    in
    let r_file (p : Algebra.place) =
      match Sync_state.before_file sync_state p with
        | Some before -> before
        | None ->
            Option.bind (dir_of p.parent) (fun dir ->
                local_file (Names.join dir p.name))
    and r_folder i =
      match Sync_state.before_folder sync_state i with
        | Some before -> before
        | None -> local_folder i
    in
    let folders = Hashtbl.create 1024 and files = ref 0 in
    let walked =
      P.fold
        (fun acc record ->
          match record with
            | `File (p, m) ->
                incr files;
                Narrate.progress narrate "reading the main's tree: %s"
                  (Narrate.count !files "file");
                Hashtbl.replace seen (`File p) ();
                let v = Some (Log_entry.Known m) in
                if same_file (r_file p) v then acc
                else `File (p, None, v) :: acc
            | `Folder (i, place) ->
                Hashtbl.replace seen (`Folder i) ();
                Hashtbl.replace folders i place;
                if r_folder i = Some place then acc
                else `Folder (i, None, Some place) :: acc)
        []
    in
    match fetch t with
      | `Pruned -> state_read ~narrate ()
      | `Entries entries -> (
          match List.find_map unfollowable entries with
            | Some s ->
                Atomic.set stuck (Some s);
                Fail.raise_ Fail.Corrupt
                  "log entry %d cannot be followed and the tree head has not \
                   passed it"
                  s.n
            | None ->
                let gone () =
                  List.filter_map
                    (fun (k : Algebra.key) ->
                      if Hashtbl.mem seen k then None
                      else (
                        Hashtbl.replace seen k ();
                        match k with
                          | `File p -> Some (`File (p, None, None))
                          | `Folder i -> Some (`Folder (i, None, None))))
                    (local_keys ()
                    @ List.map Algebra.key_of (Sync_state.pending sync_state))
                in
                let replayed = theirs_of entries in
                List.iter
                  (function
                    | `Folder (i, _, Some place) ->
                        Hashtbl.replace folders i place
                    | `Folder (i, _, None) -> Hashtbl.remove folders i
                    | `File _ -> ())
                  replayed;
                (* 05 §4.7 step 6: what the records hold that is no part of a
                   tree, a folder from which the root is not reached and a
                   file in a folder the tree lacks, is left out. *)
                let rec rooted seen i =
                  Folder_id.is_root i
                  || (not (List.exists (Folder_id.equal i) seen))
                     &&
                       match Hashtbl.find_opt folders i with
                       | Some (place : Algebra.place) ->
                           rooted (i :: seen) place.parent
                       | None -> false
                in
                let unrooted =
                  Hashtbl.fold
                    (fun i _ acc -> if rooted [] i then acc else i :: acc)
                    folders []
                in
                List.iter
                  (fun i ->
                    Log.warn "state read: folder %s is not part of the tree"
                      (Folder_id.to_string i);
                    Hashtbl.remove folders i)
                  unrooted;
                let orphans =
                  List.map (fun i -> `Folder (i, None, None)) unrooted
                  @ Hashtbl.fold
                      (fun (k : Algebra.key) () acc ->
                        match k with
                          | `File p
                            when (not (Folder_id.is_root p.parent))
                                 && not (Hashtbl.mem folders p.parent) ->
                              Log.warn
                                "state read: %s/%s is in a folder the tree \
                                 lacks"
                                (Folder_id.to_string p.parent)
                                p.name;
                              `File (p, None, None) :: acc
                          | _ -> acc)
                      seen []
                in
                let all =
                  List.fold_left
                    (fun acc c -> Keys.add (Algebra.key_of c) c acc)
                    Keys.empty
                    (gone () @ walked @ replayed @ orphans)
                in
                {
                  head = t + List.length entries;
                  theirs = List.map snd (Keys.bindings all);
                  read = `State (!files, Hashtbl.length folders);
                })

  (* publication §4.7. Once its entry is gone the in-flight record cannot say
     whether the batch was committed, so the merge decides key by key. *)
  let arrive_by_state ?narrate () =
    let { head; theirs; read } = state_read ?narrate () in
    Sync_state.clear_in_flight sync_state;
    let changed = merge_and_enact ~head:(Some head) theirs in
    Sync_state.state_read sync_state;
    (read, changed)

  (* The folders whose views a batch was committed from (publication §4.11):
     those holding a key of it, and their ancestors up to the root. *)
  let views_of (batch : Log_entry.command list) =
    let rec up acc id =
      if List.exists (Folder_id.equal id) acc then acc
      else (
        let acc = id :: acc in
        match local_folder id with
          | Some place -> up acc place.parent
          | None -> acc)
    in
    let parent = function
      | Some (place : Algebra.place) -> [place.parent]
      | None -> []
    in
    List.fold_left up []
      (List.concat_map
         (function
           | `File ((p : Algebra.place), _, _) -> [p.parent]
           | `Folder (_, before, after) -> parent before @ parent after)
         batch)

  let commit_position n batch =
    if C.lazy_tree then (
      let at_n id f = Option.iter f (Mirror.key_of_id mirror id) in
      List.iter
        (fun id -> at_n id (fun dir -> set_folder_position dir n))
        (views_of batch);
      (* publication §4.11: a folder the entry creates is a view at [n]. *)
      List.iter
        (function
          | `Folder (i, None, Some _) ->
              at_n i (fun dir ->
                  set_folder_position dir n;
                  mark_pulled dir)
          | _ -> ())
        batch)
    else Sync_state.set_position sync_state n

  (* The [Won] step (publication §4.5): the staged edits it committed are
     promoted, then the before-values, the position and the in-flight
     record. *)
  let won n (batch : Log_entry.command list) =
    let paths =
      List.sort_uniq String.compare
        (List.concat_map
           (function
             | `File (p, _, _) -> Option.to_list (path_of p) | `Folder _ -> [])
           batch)
    in
    with_meta (fun () ->
        with_keys paths (fun () ->
            List.iter
              (function
                | `File (p, _, after) when alike_file (l_base.file p) after ->
                    Option.iter promote_held (path_of p)
                | _ -> ())
              batch;
            Sync_state.drop_many sync_state
              (List.filter_map
                 (function
                   | `File (p, _, after) ->
                       clear_damaged p;
                       if same_file (l_base.file p) after then Some (`File p)
                       else (
                         Sync_state.set_file sync_state p after;
                         None)
                   | `Folder (i, _, after) ->
                       if local_folder i = after then Some (`Folder i)
                       else (
                         Sync_state.set_folder sync_state i after;
                         None))
                 batch);
            commit_position n batch;
            Sync_state.clear_in_flight sync_state));
    Log_store.cursor_note log n;
    Rt.Signal.broadcast settled_signal;
    (* 08 §3.2 on_upload_done: a host that marks a file in sync at commit
       learns of it here. *)
    changed paths

  let missing_of = function
    | Fail.E { kind = Missing_chunks names; _ } ->
        Some (List.filter_map Chunk_key.of_string names)
    | _ -> None

  (* The bytes of chunk [i] of [m] where this client holds them without
     asking the main: a staged body, or a whole group of its cache. *)
  let held path (m : Manifest.t) i =
    let cc = Cache.cc cache in
    let cached (m : Manifest.t) i =
      let g = Cache.group_of ~cc m (Cache.group_index ~cc m i) in
      if not (Cache.is_whole cache g.gkey) then None
      else
        Option.map
          (Cache.verified_member cache g)
          (List.find_opt (fun (x : Cache.member) -> x.index = i) g.members)
    in
    let bytes =
      match Staged.edit staged path with
        | Some ({ content = Whole _; _ } as e) -> Some (`Staged e)
        | Some ({ content = Slots slots; _ } as e)
          when i < Array.length slots && slots.(i) <> Staged.Inherit ->
            Some (`Staged e)
        | Some _ -> (
            match cached m i with
              | Some b -> Some (`Bytes b)
              | None ->
                  Option.bind (Mirror.manifest mirror path) (fun base ->
                      if i < base.count then
                        Option.map (fun b -> `Bytes b) (cached base i)
                      else None))
        | None -> Option.map (fun b -> `Bytes b) (cached m i)
    in
    let bytes =
      match bytes with
        | Some (`Bytes b) -> Some b
        | Some (`Staged e) ->
            Some
              (read_staged path e ~off:(i * m.chunk_size)
                 ~len:(Chunking.length ~size:m.size ~cs:m.chunk_size i))
        | None -> None
    in
    match bytes with
      | Some b
        when Chunk_key.equal (Chunk_key.of_bigstring b) (Manifest.key m i) ->
          Some b
      | _ -> None

  (* publication §4.5, missing chunks: each is sent again from the bytes this
     client holds, its staged bodies or its cache; a file with a chunk it
     holds nowhere is left out and reported. *)
  let chunks_refused (batch : Log_entry.command list) missing =
    R.drop_memo missing;
    let lacks ck = List.exists (Chunk_key.equal ck) missing in
    List.iter
      (function
        | `File (p, _, Some (Log_entry.Known m))
          when List.exists lacks (Manifest.keys m) -> (
            match path_of p with
              | None -> ()
              | Some path ->
                  with_key path (fun () ->
                      (* A value the key no longer holds is no longer pushed. *)
                      if alike_file (l_base.file p) (Some (Known m)) then (
                        let sent i =
                          let ck = Manifest.key m i in
                          (not (lacks ck))
                          ||
                            match
                              try held path m i with
                                | (Stop.Stopping | Rt.Cancelled) as e -> raise e
                                | _ -> None
                            with
                            | Some b ->
                                R.put_chunk ck b;
                                true
                            | None -> false
                        in
                        if not (List.for_all sent (List.init m.count Fun.id))
                        then (
                          Log.warn
                            "%s: the main lacks its content and this client \
                             has no bytes to send again"
                            path;
                          Mutex.protect damaged_m (fun () ->
                              Hashtbl.replace damaged p
                                (path, Log_entry.identity_of m))))))
        | _ -> ())
      batch

  (* publication §4.6, "Who": a read-only client writes nothing to the main. *)
  let commit n body batch =
    if C.read_only then
      Fail.raise_ Fail.Read_only
        "%d changes cannot be published: this domain is read-only"
        (List.length batch);
    match Log_store.create_entry log n body with
      | `Won ->
          won n batch;
          `Committed n
      | `Held -> `Refused
      | exception e -> (
          match missing_of e with
            | Some missing ->
                Sync_state.clear_in_flight sync_state;
                chunks_refused batch missing;
                `Refused
            | None -> raise e)

  let batch_of_body body =
    match Log_entry.decode body with
      | `Entry e -> e.commands
      | `Later_version _ | `Corrupt _ ->
          Fail.corrupt "the in-flight record does not hold an entry"

  (* publication §4.8, RECOVER. *)
  let recover_in_flight () =
    match Sync_state.in_flight sync_state with
      | None -> ()
      | Some { n; body } -> (
          match Log_store.read_entry log n with
            | Some e when e.bytes = body ->
                (* The claim's answer never came, so nothing queued the entry
                   for the copies. *)
                Tsync_store.Composite.owe C.composite (Key.log_entry d n);
                won n (batch_of_body body)
            | Some _ -> Sync_state.clear_in_flight sync_state
            | None when Log_store.tree_head log >= n ->
                if C.lazy_tree then Sync_state.clear_in_flight sync_state
                else ignore (arrive_by_state ())
            | None -> ignore (commit n body (batch_of_body body)))

  (* The record is read under the metadata lock: one seen without it may be
     that of an enactment still running, a host's pull on a lazy tree, which
     clears it before it lets the lock go. *)
  let complete_arrival () =
    if Sync_state.arrival sync_state <> None then
      changed
        (with_meta (fun () ->
             match Sync_state.arrival sync_state with
               | None -> []
               | Some a ->
                   let locked = paths_of a in
                   with_keys locked (fun () ->
                       run_arrival ~recovered:true ~locked a)))

  (* publication §4.4: what was merged, and how many paths it changed. *)
  let arrive ?narrate ?(full = false) () =
    complete_arrival ();
    recover_in_flight ();
    match position () with
      | None -> arrive_by_state ?narrate ()
      | Some _ when full || Sync_state.needs_state sync_state ->
          arrive_by_state ?narrate ()
      | Some h -> (
          match fetch h with
            | `Pruned -> arrive_by_state ?narrate ()
            | `Entries [] ->
                Atomic.set stuck None;
                (`Entries 0, 0)
            | `Entries entries -> (
                match List.find_map unfollowable entries with
                  | Some s when Atomic.get tree_head_seen >= s.n ->
                      arrive_by_state ?narrate ()
                  | Some s ->
                      Atomic.set stuck (Some s);
                      Fail.raise_ Fail.Corrupt
                        "log entry %d cannot be followed: fetching and pushing \
                         stop until it is voided or this client is upgraded"
                        s.n
                  | None -> (
                      Atomic.set stuck None;
                      let theirs = theirs_of entries in
                      let head = h + List.length entries in
                      (* publication §4.4: entries that are no batch over [R]
                         mean [R] is not the main's tree at [h], and merging
                         them would invent conflicts. *)
                        match
                          with_meta (fun () ->
                              Algebra.well_formed
                                (Algebra.apply (r_of (pending ())) theirs)
                                (List.map Algebra.key_of theirs))
                        with
                        | Ok () ->
                            ( `Entries (List.length entries),
                              merge_and_enact ~head:(Some head) theirs )
                        | Error why ->
                            Log.warn
                              "%s: entries %d to %d do not apply to the local \
                               tree (%s); reading the main's tree"
                              (Domain_name.to_string d) (h + 1) head why;
                            arrive_by_state ?narrate ())))

  (* android §8 pull_page. *)
  let default_pull_page = 256

  (* The commands a pull of one folder merges (publication §4.11): the last
     value the entries give every key that any of them touched in the folder,
     so a key that left the view and changed again is still seen leaving. *)
  let view_commands id (entries : Log_store.entry list) =
    let touched = Hashtbl.create 16 in
    List.iter
      (fun e ->
        List.iter
          (fun c ->
            if concerns id c then Hashtbl.replace touched (Algebra.key_of c) ())
          (Option.value ~default:[] (Log_store.commands e)))
      entries;
    List.filter
      (fun c -> Hashtbl.mem touched (Algebra.key_of c))
      (theirs_of entries)

  (* publication §4.3: an entry no reader can follow is read past by state
     once the tree head has passed it. *)
  let followable entries =
    match List.find_map unfollowable entries with
      | None -> `Yes
      | Some s when Log_store.tree_head log >= s.n -> `By_state
      | Some s ->
          Fail.raise_ Fail.Corrupt
            "log entry %d cannot be followed and the tree head has not passed \
             it"
            s.n

  let pull_id dir =
    match Mirror.folder_id mirror dir with
      | Some id -> id
      | None ->
          Fail.raise_ Fail.Unprepared "%s: this client has not resolved it" dir

  (* publication §4.11, by state: the folder's records at the tree head and the
     entries after it. *)
  let by_state dir id =
    let t = Log_store.tree_head log in
    let records =
      T.children
        ~on_unusable:
          (Tree.Skip (fun u -> Log.debug "pull: %s" (Tree.describe_unusable u)))
        id
    in
    match fetch t with
      | `Pruned -> Fail.raise_ Fail.Link "the log moved under a pull of %s" dir
      | `Entries entries ->
          (match followable entries with
            | `Yes -> ()
            | `By_state ->
                Fail.raise_ Fail.Link "the tree head moved under a pull of %s"
                  dir);
          let walked : Log_entry.command list =
            List.map
              (fun (e : Tree.entry) ->
                match e.body with
                  | File m ->
                      `File
                        ( { Algebra.parent = id; name = m.name },
                          None,
                          Some (Log_entry.Known m) )
                  | Dir m ->
                      `Folder
                        (m.id, None, Some { Algebra.parent = id; name = m.name }))
              records
          in
          let held =
            with_meta (fun () ->
                children_of dir id
                @ List.filter_map
                    (fun c ->
                      if concerns id c then Some (Algebra.key_of c) else None)
                    (pending ()))
          in
          let gone =
            List.map
              (function
                | `File p -> `File (p, None, None)
                | `Folder i -> `Folder (i, None, None))
              held
          in
          let all =
            List.fold_left
              (fun acc c -> Keys.add (Algebra.key_of c) c acc)
              Keys.empty
              (gone @ walked @ view_commands id entries)
          in
          (t + List.length entries, List.map snd (Keys.bindings all))

  (* A folder moved into one this client does not hold leaves the view. *)
  let leaving id =
    List.map (function
      | `Folder (i, before, Some (place : Algebra.place))
        when (not (Folder_id.equal place.parent id))
             && (not (Folder_id.is_root place.parent))
             && Mirror.key_of_id mirror place.parent = None ->
          `Folder (i, before, None)
      | c -> c)

  (* One arrival for the folder's view; how many changes it made. *)
  let merge_view dir id (head, theirs) =
    let theirs = leaving id theirs in
    if theirs = [] then (
      (* android §3.2: a view no entry concerns is at [head] what it was at
         its position. The position is written even when the pass record
         gives it, since the next pull marker leaves that record. *)
      if own_position dir <> Some head then set_folder_position dir head;
      0)
    else merge_and_enact ~view:id ~head:(Some head) theirs

  let removes : Log_entry.command -> bool = function
    | `File (_, _, None) | `Folder (_, _, None) -> true
    | _ -> false

  (* publication §4.11: a pull by state, [page] keys per arrival, its removals
     first; only the last page sets the folder's position, so a pull cut short
     is read by state again. *)
  let merge_by_state ~page dir id =
    let head, commands = by_state dir id in
    let removals, rest = List.partition removes commands in
    let rec pages n changed = function
      | cs when List.compare_length_with cs page <= 0 ->
          Log.debug "pull of %s by state: %d keys in %d arrivals" dir
            (List.length commands) n;
          changed + merge_view dir id (head, cs)
      | cs ->
          let now = leaving id (List.take page cs) in
          let changed =
            if now = [] then changed
            else changed + merge_and_enact ~view:id ~head:None now
          in
          pages (n + 1) changed (List.drop page cs)
    in
    pages 1 0 (removals @ rest)

  (* publication §4.11, a pull: an arrival for one folder, by the entries
     after its position, or by state when it has none or they are pruned;
     whether it changed the local tree. android §3.2: a page at a time, each
     merged before the next is read. *)
  let pull_folder ?(page = default_pull_page) dir =
    let id = pull_id dir in
    let merge = merge_view dir id in
    let rec pages h changed =
      match fetch ~max:page h with
        | `Pruned -> changed + merge_by_state ~page dir id
        | `Entries entries -> (
            match followable entries with
              | `By_state -> changed + merge_by_state ~page dir id
              | `Yes ->
                  let head = h + List.length entries in
                  let changed =
                    changed + merge (head, view_commands id entries)
                  in
                  if List.length entries < page then changed
                  else pages head changed)
    in
    let changed =
      match folder_position dir with
        | None -> merge_by_state ~page dir id
        | Some h -> pages h 0
    in
    mark_pulled dir;
    changed > 0

  (* android §3.2: every folder with a pull marker. *)
  let walk_held () =
    let rec walk dir local acc =
      let marked = Fs.exists (Filename.concat local pulled_name) in
      let acc = if marked then dir :: acc else acc in
      List.fold_left
        (fun acc name ->
          if Mirror.child_kind mirror ~dir:local name = `Dir then
            walk (Names.join dir name) (Mirror.child_path local name) acc
          else acc)
        acc (Mirror.names mirror dir)
    in
    walk "" (Mirror.path mirror "") []

  let copy_held folders =
    List.sort compare
      (Hashtbl.fold
         (fun dir h acc -> (dir, { h with id = h.id }) :: acc)
         folders [])

  (* The held folders, from the list when no folder moved since its walk. *)
  (* A folder moved during the walk may sit where the walk did not look for it:
     the walk is done again until no move lands in it. *)
  let rec held ?(attempts = 3) () =
    let known =
      Mutex.protect held_m (fun () ->
          match !held_list with
            | Some l when l.moves = Mirror.folders_moved mirror ->
                Some (copy_held l.folders)
            | _ ->
                held_list := None;
                None)
    in
    match known with
      | Some held -> held
      | None ->
          let writes = Mutex.protect held_m (fun () -> !held_writes) in
          let moves = Mirror.folders_moved mirror in
          let folders = Hashtbl.create 64 in
          List.iter
            (fun dir ->
              Hashtbl.replace folders dir
                {
                  id = Mirror.folder_id mirror dir;
                  own = own_position dir;
                  marker = marker_ms dir;
                })
            (walk_held ());
          let moved = Mirror.folders_moved mirror <> moves in
          Mutex.protect held_m (fun () ->
              if !held_writes = writes && not moved then
                held_list := Some { folders; moves });
          if not moved then copy_held folders
          else if attempts > 1 then held ~attempts:(attempts - 1) ()
          else
            Fail.raise_ Fail.Local
              "folders kept moving while the held ones were walked: the next \
               refresh walks again"

  (* The folders a command changes the children of. *)
  let touched : Log_entry.command -> Folder_id.t list = function
    | `File (p, _, _) -> [p.parent]
    | `Folder (_, before, after) ->
        List.filter_map
          (Option.map (fun (place : Algebra.place) -> place.parent))
          [before; after]

  type view = { dir : string; id : Folder_id.t; mutable position : int }

  (* android §3.2, a refresh pass: the log read once from the oldest position,
     each page merged into the views it touches. A view with no position, or
     a log pruned past the oldest, is pulled on its own. *)
  let pull_pass ?(page = default_pull_page) ~stop ~fresh () : Engine_intf.pass =
    (* The record stands for every folder pulled before its start, fresh or not. *)
    let start = Unix.gettimeofday () *. 1000. in
    let held = held () in
    let is_fresh (_, (h : held_folder)) =
      Option.fold ~none:false ~some:fresh h.id
    in
    let dirs = if List.for_all is_fresh held then [] else held in
    let changed = ref [] in
    let entries_read = ref 0 in
    let note dir n = if n > 0 then changed := dir :: !changed in
    (* A folder this pass's pages removed or moved is no longer there to
       pull; any other failure ends the pass, as a page's would. *)
    let alone dir =
      if not (stop ()) then (
        match pull_folder ~page dir with
          | true -> changed := dir :: !changed
          | false -> ()
          | exception Fail.E { kind = Unprepared | Absent; reason; _ } ->
              Log.debug "pass: %s left out: %s" dir reason)
    in
    let views, unpositioned =
      List.partition_map
        (fun (dir, (h : held_folder)) ->
          match (h.id, position_of ~own:h.own ~marker:h.marker) with
            | Some id, Some position -> Left { dir; id; position }
            | _ -> Right dir)
        dirs
    in
    let by_id = Hashtbl.create (List.length views) in
    List.iter (fun v -> Hashtbl.add by_id v.id v) views;
    let merge_page entries head =
      let ids = Hashtbl.create 16 in
      List.iter
        (fun e ->
          List.iter
            (fun c -> List.iter (fun i -> Hashtbl.replace ids i ()) (touched c))
            (Option.value ~default:[] (Log_store.commands e)))
        entries;
      Hashtbl.iter
        (fun id () ->
          List.iter
            (fun v ->
              let mine =
                List.filter
                  (fun (e : Log_store.entry) -> e.n > v.position)
                  entries
              in
              match view_commands v.id mine with
                | [] -> ()
                | theirs ->
                    note v.dir (merge_view v.dir v.id (head, theirs));
                    v.position <- head)
            (Hashtbl.find_all by_id id))
        ids
    in
    let rec read from =
      if stop () then `Stopped
      else (
        match fetch ~max:page from with
          | `Pruned -> `Pruned
          | `Entries entries -> (
              entries_read := !entries_read + List.length entries;
              match followable entries with
                | `By_state -> `Unreadable
                | `Yes ->
                    let head = from + List.length entries in
                    merge_page entries head;
                    if List.length entries < page then `Head head else read head
              ))
    in
    let ended, covered =
      match views with
        | [] -> ((if dirs = [] && held <> [] then `Fresh else `Head), [])
        | v :: rest -> (
            let oldest =
              List.fold_left (fun m v -> Int.min m v.position) v.position rest
            in
            match read oldest with
              | `Stopped -> (`Stopped, [])
              | (`Pruned | `Unreadable) as ended ->
                  List.iter (fun v -> alone v.dir) views;
                  (ended, List.map (fun v -> v.dir) views)
              | `Head head ->
                  write_pass_record { entry = head; start };
                  (`Head, List.map (fun v -> v.dir) views))
    in
    let covered =
      if stop () then covered
      else (
        List.iter alone unpositioned;
        covered @ unpositioned)
    in
    {
      held = List.length held;
      covered;
      changed = List.sort_uniq String.compare !changed;
      entries = !entries_read;
      ended;
    }

  (* publication §4.5: the entry this client creates of a batch. *)
  let entry_of batch : Log_entry.t =
    { author = C.client_uuid; projector = projector (); commands = batch }

  (* [List.memq] over [commands] in constant time: a command's key finds the
     few it may be among. *)
  let memq_set (commands : Log_entry.command list) =
    let by_key = Hashtbl.create 16 in
    List.iter (fun c -> Hashtbl.add by_key (Algebra.key_of c) c) commands;
    fun c -> List.memq c (Hashtbl.find_all by_key (Algebra.key_of c))

  (* publication §4.5, "which batch": the pushable commands, without the
     removals an Owed edit still inherits from, as many as an entry holds; and
     no removal of content that a command left out creates elsewhere. *)
  let choose_batch () : Log_entry.command list =
    let all = List.filter (fun c -> not (null c)) (pending ()) in
    let created : Log_entry.command -> string option = function
      | `File (_, _, Some v) -> Log_entry.identity v
      | _ -> None
    and removed : Log_entry.command -> string option = function
      | `File (_, Some before, _) -> Log_entry.identity before
      | _ -> None
    in
    let inherited = Hashtbl.create 16 in
    List.iter
      (fun (path, (e : Staged.edit)) ->
        if e.state = Owed then
          Option.iter
            (fun m -> Hashtbl.replace inherited (Log_entry.identity_of m) ())
            (Mirror.manifest mirror path))
      (Staged.edits staged);
    let pushable : Log_entry.command -> bool = function
      | `File (_, Some Unknown, _) -> false
      | `File (p, _, Some (Known m)) -> not (refused p m)
      | `File (_, _, Some (Identity _ | Unknown)) -> false
      | `File (_, _, None) | `Folder _ -> true
    in
    let held_back c =
      match removed c with Some x -> Hashtbl.mem inherited x | None -> false
    in
    let r = r_of all in
    let fits batch =
      List.length batch <= 1
      || String.length (Log_entry.encode (entry_of batch))
         <= (tuning ()).max_entry_bytes
    in
    let rec choose candidates limit =
      let steps, _ = Algebra.take ?limit ~temp:park_name r candidates in
      let batch =
        List.filter_map (function `Set c -> Some c | `Park _ -> None) steps
      in
      let in_batch = memq_set batch in
      let elsewhere = Hashtbl.create 16 in
      List.iter
        (fun c ->
          if not (in_batch c) then
            Option.iter (fun x -> Hashtbl.replace elsewhere x ()) (created c))
        all;
      let early =
        List.filter
          (fun c ->
            match removed c with
              | Some x -> created c <> Some x && Hashtbl.mem elsewhere x
              | None -> false)
          batch
      in
      if early <> [] then (
        let is_early = memq_set early in
        choose (List.filter (fun c -> not (is_early c)) candidates) limit)
      else if batch = [] && candidates <> [] && limit <> None then
        choose candidates None
      else if not (fits batch) then (
        (* publication §4.5, splitting: commands that only commit together
           share an entry, whatever its size. *)
          match choose candidates (Some (List.length batch / 2)) with
          | [] -> batch
          | smaller -> smaller)
      else batch
    in
    choose
      (removals_last
         (List.filter (fun c -> pushable c && not (held_back c)) all))
      (Some (tuning ()).max_entry_commands)

  (* The position a push is made from. On a lazy tree every folder that holds
     a pending key, and every ancestor, is pulled first, and all must stand at
     one head (publication §4.11). *)
  let push_position () =
    if not C.lazy_tree then position ()
    else (
      let views =
        List.filter_map (Mirror.key_of_id mirror)
          (with_meta (fun () -> views_of (pending ())))
      in
      List.iter (fun dir -> ignore (pull_folder dir)) views;
      match List.sort_uniq compare (List.map folder_position views) with
        | [Some h] -> Some h
        | [] -> None
        | _ ->
            Fail.raise_ Fail.Link "the head moved between the pulls of a push")

  (* publication §4.5. *)
  let push () =
    match push_position () with
      | None -> `Nothing
      | Some h -> (
          let chosen =
            with_meta (fun () ->
                match choose_batch () with
                  | [] -> None
                  | batch ->
                      let body = Log_entry.encode (entry_of batch) in
                      Sync_state.set_in_flight sync_state { n = h + 1; body };
                      Some (body, batch))
          in
          match chosen with
            | None -> `Nothing
            | Some (body, batch) -> commit (h + 1) body batch)

  (* What this owner saw of the entry after the tree head: the generation it
     watches, or the takeover it holds, and since when. *)
  type watch = { entry : int; generation : int; since : float }

  let watching : watch option ref = ref None
  let took : watch option ref = ref None

  (* publication §4.6: one entry, and whether it was projected. The settle
     and the quarantine are waited out across cycles, never inside one. *)
  let project () =
    let apply ~t ~generation (e : Log_store.entry) commands =
      let checked = ref neg_infinity and taken_over = ref false in
      (* The fibers writing one pass share the check: one makes it, the others
         wait for its answer, a failure included. *)
      let checking = Rt.Fmutex.create () in
      let before_write () =
        Rt.Fmutex.with_lock checking (fun () ->
            if
              (not !taken_over)
              && Rt.boottime () -. !checked >= (tuning ()).project_lease /. 2.
            then (
              let now = Rt.boottime () in
              taken_over :=
                Log_store.tree_head log <> t
                || fst (Log_store.takeover log e.n) <> generation;
              checked := now);
            if !taken_over then
              Fail.raise_ Fail.Link "the projection of entry %d was taken over"
                e.n)
      in
      P.apply ~width:(tuning ()).project_width ~before_write commands;
      before_write ();
      Log_store.raise_tree_head log e.n;
      Atomic.set tree_head_seen e.n
    in
    let held (w : watch option) (e : Log_store.entry) generation =
      match w with
        | Some w when w.entry = e.n && w.generation = generation -> Some w.since
        | _ -> None
    in
    let projected = ref false in
    (* §4.6: behind a main that states a projector this client commits and
       nothing more; the serving owner is the one projector there. *)
    let served =
      match projector () with Some p -> p <> C.client_uuid | None -> false
    in
    let one () =
      let t = Log_store.tree_head log in
      Atomic.set tree_head_seen t;
      (* A read-only client writes nothing to the main (§4.6, "Who"). *)
      if not (served || C.read_only) then (
        match Log_store.read_entry log (t + 1) with
          | None -> ()
          | Some e -> (
              let generation, holder = Log_store.takeover log e.n in
              let now = Rt.boottime () in
              let mine =
                (* §4.6: one projector for a domain its listener projects. *)
                C.projects_all
                ||
                  match (holder, e.read) with
                  | Some client, _ -> client = C.client_uuid
                  | None, Entry { author; projector; _ } ->
                      Option.value ~default:author projector = C.client_uuid
                  | None, _ -> false
              in
              match (mine, Log_store.commands e) with
                | true, Some commands when generation = 0 ->
                    apply ~t ~generation e commands;
                    projected := true
                | true, Some commands -> (
                    match held !took e generation with
                      | Some since
                        when now -. since >= (tuning ()).project_quarantine ->
                          apply ~t ~generation e commands;
                          projected := true
                      | Some _ -> ()
                      | None ->
                          took := Some { entry = e.n; generation; since = now })
                | true, None -> ()
                | false, _ -> (
                    match held !watching e generation with
                      | Some since ->
                          if
                            now -. since >= (tuning ()).project_settle
                            && Log_store.takeover_create log e.n
                                 ~generation:(generation + 1)
                                 ~client:C.client_uuid
                               = `Won
                          then
                            (* The quarantine runs from the takeover's creation,
                               not from before its request. *)
                            took :=
                              Some
                                {
                                  entry = e.n;
                                  generation = generation + 1;
                                  since = Rt.boottime ();
                                }
                      | None ->
                          watching :=
                            Some { entry = e.n; generation; since = now })))
    in
    one ();
    !projected

  type cycled = {
    arrival : [ `Entries of int | `State of int * int ];
    changed : int;
    committed : int;
  }

  (* One cycle (publication §4): arrive, push one entry when [push_now], which
     is false while the batch delay runs, and project one. A lazy tree arrives
     folder by folder when its host pulls, so its cycle only recovers, pushes
     and projects. *)
  let step ?narrate ?(full = false) ~push_now () =
    Rt.Fmutex.with_lock cycle_lock (fun () ->
        if C.lazy_tree then complete_arrival ();
        (* 05 §2.1: nothing is pushed or projected before the main was asked
           for its settings, the projector it states among them. *)
        ignore (R.stated ~wait:true ());
        (* §4.6, "When": the one projector of a domain projects before its
           arrival, so that a merge that fails or takes long here holds up no
           client it serves; its failure waits for the arrival and the push.
           Any other client projects after both. *)
        let first =
          if not C.projects_all then `Projected false
          else (
            try `Projected (project ()) with
              | (Stop.Stopping | Rt.Cancelled) as e -> raise e
              | e -> `Failed e)
        in
        let arrival, changed =
          if C.lazy_tree then (
            recover_in_flight ();
            (`Entries 0, 0))
          else arrive ?narrate ~full ()
        in
        let pushed = if push_now then push () else `Nothing in
        let projected =
          match first with
            | `Failed e -> raise e
            | `Projected first -> first || project ()
        in
        (arrival, changed, pushed, projected))

  (* 07 §2.6: paused, the one projector of a domain goes on projecting, and
     any other client projects nothing and takes nothing over. *)
  let project_while_paused () =
    C.projects_all
    && Rt.Fmutex.with_lock cycle_lock (fun () ->
        ignore (R.stated ~wait:true ());
        project ())

  (* Cycles until one neither pushes nor projects, for a caller that waits for
     the result. A push refused a few times in a row is left to a later call.
     A paused domain runs none (07 §2.6). *)
  let run_cycle ?narrate ?(full = false) ?(push_now = true) () =
    let rec cycles ~first ~refusals ~push_now (acc : cycled) =
      if Atomic.get paused then acc
      else (
        let arrival, changed, pushed, projected =
          step
            ?narrate:(if first then narrate else None)
            ~full:(first && full) ~push_now ()
        in
        let acc =
          {
            arrival = (if first then arrival else acc.arrival);
            changed = acc.changed + changed;
            committed =
              (acc.committed + match pushed with `Committed _ -> 1 | _ -> 0);
          }
        in
        match pushed with
          | `Committed _ -> cycles ~first:false ~refusals ~push_now acc
          | `Refused when refusals > 0 ->
              cycles ~first:false ~refusals:(refusals - 1) ~push_now acc
          | `Refused -> cycles ~first:false ~refusals ~push_now:false acc
          | `Nothing ->
              if projected then cycles ~first:false ~refusals ~push_now acc
              else acc)
    in
    cycles ~first:true ~refusals:3 ~push_now
      { arrival = `Entries 0; changed = 0; committed = 0 }

  let request_cycle () =
    Atomic.set asked true;
    wake_cycle ()

  let nudged = Atomic.make false

  let nudge () =
    Atomic.set nudged true;
    wake_cycle ()

  (* publication §4, CYCLE. A lazy tree fetches nothing on the cursor or on a
     timer (§4.11): its loop wakes to push. *)
  let cycle_loop () =
    let cursor = ref None
    and last = ref neg_infinity
    and dirty_since = ref None
    (* Whether the last cycle pushed or projected, so that the next follows at
       once, and the pushes refused in a row. *)
    and again = ref false
    and refused = ref 0
    and failing = ref None
    (* The requests the running step took, given back when it fails. *)
    and took_asked = ref false
    and took_nudged = ref false in
    (* A lazy tree cycles on no timer: its first cycle, which recovers an
       in-flight record and projects an entry a crash left, is asked for. *)
    if C.lazy_tree then Atomic.set nudged true;
    (* publication §4.5, "when": how long a push waits from [dirty_since]. The
       commands whose upload is owed are not pushable and do not fill an entry. *)
    let push_delay () =
      if
        Sync_state.pending_count sync_state - Dqueue.pending uploads
        >= (tuning ()).max_entry_commands
      then retry_floor
      else (tuning ()).batch_delay
    in
    let rec loop () =
      Stop.check ();
      took_asked := false;
      took_nudged := false;
      if Atomic.get paused then (
        if
          not
            (try project_while_paused () with
              | Stop.Stopping as e -> raise e
              | _ -> false)
        then Stop.sleep 1.;
        loop ())
      else (
        let since = Rt.Signal.version cycle_signal in
        let wait =
          match !dirty_since with
            | Some at ->
                (* A configuration the main refuses fails the step below, where
                   it is reported; it must not end the loop here. *)
                let delay =
                  try push_delay () with
                    | (Stop.Stopping | Rt.Cancelled) as e -> raise e
                    | _ -> retry_floor
                in
                max 0.05 (min sweep (delay -. (Rt.now () -. at)))
            | None -> sweep
        in
        (* A request made before [since] was read sent its wake before it
           too: the wait would not see it (pitfall A-2.8). *)
        if not (!again || Atomic.get asked || Atomic.get nudged) then (
          try
            Rt.first ~detach:true
              ((if C.lazy_tree then []
                else [(fun () -> Log_store.cursor_wait log !cursor)])
              @ [
                  (fun () -> Rt.Signal.wait ~since cycle_signal);
                  (fun () -> Stop.sleep wait);
                ])
          with
            | Stop.Stopping -> raise Stop.Stopping
            | _ -> ());
        (* 07 §2.6: a pause made during the wait holds the cycle that was
           due. *)
        if not (Atomic.get paused) then (
          match
            let token =
              if C.lazy_tree then None else Log_store.cursor_token log
            in
            if Sync_state.pending_count sync_state > 0 && !dirty_since = None
            then dirty_since := Some (Rt.now ());
            let push_due =
              match !dirty_since with
                | Some at -> Rt.now () -. at >= push_delay ()
                | None -> false
            in
            let was_asked = Atomic.exchange asked false in
            let was_nudged = Atomic.exchange nudged false in
            took_asked := was_asked;
            took_nudged := was_nudged;
            let ran = !again || was_nudged in
            again := false;
            if
              was_asked || push_due || ran
              || (not C.lazy_tree)
                 && (token <> !cursor || Rt.now () -. !last >= sweep)
            then (
              last := Rt.now ();
              let _, _, pushed, projected =
                step ~push_now:(was_asked || push_due) ()
              in
              cursor := token;
              let pending = Sync_state.pending_count sync_state > 0 in
              (match pushed with
                | `Committed _ ->
                    refused := 0;
                    (* What is left was due with what was pushed. *)
                    if not pending then dirty_since := None
                    else if was_asked then Atomic.set asked true
                | `Refused ->
                    incr refused;
                    (* publication §4.5: refused that often, the push is left
                       to the next delay, not tried again at every wake. *)
                    if !refused > 3 then dirty_since := Some (Rt.now ())
                | `Nothing ->
                    refused := 0;
                    if was_asked || push_due then
                      dirty_since := if pending then Some (Rt.now ()) else None);
              again :=
                projected
                ||
                  match pushed with
                  | `Committed _ -> true
                  | `Refused -> !refused <= 3
                  | `Nothing -> false)
          with
            | () ->
                if !failing <> None then Log.info "cycles run again";
                failing := None;
                Atomic.set cycle_failing None
            | exception ((Stop.Stopping | Rt.Cancelled) as e) -> raise e
            | exception e ->
                let reason = Printexc.to_string e in
                if !failing <> Some reason then
                  Log.info "cycle failed, retrying until it runs: %s" reason;
                failing := Some reason;
                Atomic.set cycle_failing (Some reason);
                if !took_asked then Atomic.set asked true;
                if !took_nudged then Atomic.set nudged true;
                Stop.sleep retry_floor);
        loop ())
    in
    try loop () with Stop.Stopping -> ()

  (* publication §4.8 steps 1 to 5, at ownership start; the in-flight record
     waits for the first cycle. *)
  let recover_local () =
    List.iter
      (fun id ->
        match Dqueue.Records.read intents id with
          | `Gone -> ()
          | `Body body -> (
              match Local_ops.decode_intent body with
                | None -> Dqueue.Records.set_aside intents id
                | Some op ->
                    with_meta (fun () -> redo op);
                    Dqueue.Records.complete intents id))
      (Dqueue.Records.list intents);
    complete_arrival ();
    with_meta (fun () ->
        List.iter
          (fun c ->
            if null c then Sync_state.drop sync_state (Algebra.key_of c))
          (pending ());
        List.iter
          (fun (path, (_ : Staged.edit)) ->
            match place_opt path with
              | None -> ()
              | Some p ->
                  if
                    (* publication §4.8 steps 3 and 4. *)
                    Sync_state.before_file sync_state p = None
                  then
                    with_key path (fun () ->
                        promote_clean path;
                        if Staged.edit staged path <> None then
                          Sync_state.record_file sync_state p
                            (mirror_value path)))
          (Staged.edits staged));
    let recorded =
      List.filter_map
        (fun id ->
          match Dqueue.Records.read upload_log id with
            | `Body body ->
                Option.map
                  (fun (u : Local_ops.upload) -> u.file)
                  (Local_ops.upload_kind.decode body)
            | `Gone -> None)
        (Dqueue.Records.list upload_log)
    in
    List.iter
      (fun (path, (e : Staged.edit)) ->
        match place_opt path with
          | Some place when e.state = Owed && not (List.mem place recorded) ->
              post_put path
          | _ -> ())
      (Staged.edits staged)
end
