open Tsync_core

type t = {
  root : string;
  manifests : string;
  folders : string;
  by_path : string;
  key_prefix : string;
  by_fid : fid_index ref;
  by_fid_m : Mutex.t;
  fid_rewrite_at : int ref;  (** changes that start the next rewrite *)
  folders_moved : int Atomic.t;  (** folders moved or removed *)
  mutable touched : (string, unit) Hashtbl.t option;
      (** paths written or moved into since the last {!take_touched}; [None]
          until a first call, so a process that never drains keeps nothing *)
  touched_m : Mutex.t;
  folder_names : string option Stat_memo.t;  (** see {!recorded_name} *)
  listings : listed list Stat_memo.t;  (** see {!names} *)
  marker_ids : Folder_id.t option Stat_memo.t;  (** see {!reverse_leaf} *)
  reverse_names : string option Stat_memo.t;  (** see {!reverse_leaf} *)
  kind : Name_kind.t option Atomic.t;  (** see {!name_kind} *)
  kind_m : Mutex.t;
}

(** A folder's child as {!names} remembers it: a file's real name, or a
    subfolder's local name, whose real name its own records give. *)
and listed = File_name of string option | Subfolder of string

(** File id → path (04 §2.3). *)
and fid_index =
  | Unbuilt  (** nothing to keep: the build's walk sees every marker *)
  | Building of building
  | Ready of Fid_index.t
  | Saved of Fid_index.t
      (** written to the base file, which the next change removes *)

and building = {
  pending : (Fid_index.t -> unit) Queue.t;
      (** changes made during the build, applied when it completes *)
  ready : unit Rt.Promise.t;  (** this build's outcome *)
}

(* The Stat_memo budgets: folders for each, names for the listings, about 6 MiB
   in all at most. *)
let folders_remembered = 4096
let names_remembered = 32768
let min_fid_rewrite = 4096

let create ?kind ~cache_root domain =
  let root = Filename.concat cache_root (Domain_name.to_string domain) in
  {
    root;
    manifests = Filename.concat root "manifests";
    folders = Filename.concat root "folders";
    by_path = Filename.concat (Filename.concat root "folders") "by-path";
    key_prefix = Key.prefix_to_string (Key.manifests domain);
    by_fid = ref Unbuilt;
    by_fid_m = Mutex.create ();
    fid_rewrite_at = ref min_fid_rewrite;
    folders_moved = Atomic.make 0;
    touched = None;
    touched_m = Mutex.create ();
    folder_names = Stat_memo.create ~budget:folders_remembered ~root ();
    listings =
      Stat_memo.create ~budget:names_remembered ~root
        ~weight:(fun l -> 1 + List.length l)
        ();
    marker_ids = Stat_memo.create ~budget:folders_remembered ~root ();
    reverse_names = Stat_memo.create ~budget:folders_remembered ~root ();
    kind = Atomic.make kind;
    kind_m = Mutex.create ();
  }

let folders_moved t = Atomic.get t.folders_moved

let touch t rel =
  Mutex.protect t.touched_m (fun () ->
      Option.iter (fun h -> Hashtbl.replace h rel ()) t.touched)

let take_touched t =
  Mutex.protect t.touched_m (fun () ->
      match t.touched with
        | None ->
            t.touched <- Some (Hashtbl.create 64);
            []
        | Some h ->
            let l = Hashtbl.fold (fun p () acc -> p :: acc) h [] in
            Hashtbl.reset h;
            l)

let fid_snapshot t = Filename.concat t.root "file-ids-index"

(* 04 §2.3: every entry to an unsynced temporary file, mapped and removed, so
   only later changes are held in memory; on failure they all stay there. *)
let compact_fid_index t idx =
  let rewritten =
    if Fid_index.changes idx = 0 then Some idx
    else (
      match Fid_index.write_temp ~sync:false idx ~dir:t.root with
        | exception e ->
            Log.warn "cannot write the file-id index: %s" (Printexc.to_string e);
            None
        | tmp ->
            let mapped = Fid_index.map tmp in
            ignore (Fs.release tmp);
            mapped)
  in
  match rewritten with
    | Some m ->
        t.fid_rewrite_at := max min_fid_rewrite (Fid_index.base_entries m / 8);
        m
    | None ->
        t.fid_rewrite_at := 2 * Fid_index.changes idx;
        idx

let with_fid_index t f =
  let apply idx =
    f idx;
    t.by_fid :=
      Ready
        (if Fid_index.changes idx > !(t.fid_rewrite_at) then
           compact_fid_index t idx
         else idx)
  in
  Mutex.protect t.by_fid_m (fun () ->
      match !(t.by_fid) with
        | Unbuilt -> ()
        | Building b -> Queue.push f b.pending
        | Ready idx -> apply idx
        | Saved idx ->
            ignore (Fs.release (fid_snapshot t));
            apply idx)

let root t = t.root
let path t rel = Local_name.path t.manifests rel
let dir_marker = Local_name.dir_marker
let name_marker = Local_name.name_marker

let own_marker dir leaf =
  Filename.concat dir (".tsync-own-" ^ Xxh.hex16 (Xxh.string leaf))

let keep_marker dir leaf =
  Filename.concat dir (".tsync-keep-" ^ Xxh.hex16 (Xxh.string leaf))

let folder_keep_marker dir = Filename.concat dir ".tsync-keep"

(* 04 §2.3: the file-id marker of a file entry with leaf [leaf]. *)
let fid_marker dir leaf =
  Filename.concat dir (".tsync-fid-" ^ Xxh.hex16 (Xxh.string leaf))

(* A non-durable write waits for the caller's syncfs. Where that is no barrier,
   it fsyncs its data, so it is never torn (pitfall B-1.12). *)
let write ?(durable = true) p data =
  if durable then Fs.durable_replace p data
  else if Fs.syncfs_is_barrier then Fs.replace_unsynced p data
  else Fs.replace p data

(* Skip the write when the file already holds these bytes, so a directory's
   mtime moves only when its set of children changes. *)
let write_if_changed ?durable p data =
  if Fs.read_file_opt p <> Some data then write ?durable p data

let parse_marker body =
  match Folder.classify_marker body with `Marker m -> Some m | _ -> None

(* 01 §2.8: the name an entry records. A folder without a valid marker and an
   entry that does not decode record none, and hold whatever name reaches
   them. *)
let recorded p (st : Unix.LargeFile.stats) =
  match st.st_kind with
    | S_DIR -> Local_name.folder_name p
    | S_REG ->
        Option.map
          (fun (m : Manifest.t) -> m.name)
          (Option.bind (Fs.read_file_opt p) Manifest.decode)
    | _ -> None

let split rel = if rel = "" then [] else String.split_on_char '/' rel

let folder_id_at p =
  Option.bind
    (Fs.read_file_opt (dir_marker p))
    (fun b -> Option.map (fun (m : Folder.marker) -> m.id) (parse_marker b))

(* {!recorded}, a folder's remembered under its own stamp, which writing its
   marker moves; [st] is the caller's lstat of [p].

   A file's name is held by its folder's listing ({!names}) instead. *)
let recorded_name t p (st : Unix.LargeFile.stats) =
  match st.st_kind with
    | S_DIR ->
        Stat_memo.find_or_read t.folder_names p st (fun () -> recorded p st)
    | _ -> recorded p st

(* {!Local_name.reverse_leaf}: the id under the folder's stamp, the leaf under
   the reverse entry's, which is only ever replaced by a rename.

   [st] is the caller's lstat of [p]. *)
let reverse_leaf t p st =
  match Stat_memo.find_or_read t.marker_ids p st (fun () -> folder_id_at p) with
    | None -> None
    | Some id -> (
        let entry = Local_name.reverse_entry ~folders:t.folders id in
        match Fs.lstat_opt entry with
          | Some est ->
              Stat_memo.find_or_read t.reverse_names entry est (fun () ->
                  Option.bind (Fs.read_file_opt entry) Local_name.reverse_name)
          | None -> None)

let checked_record t = Filename.concat t.root "names-checked"

(* 01 §2.8: an entry whose spelling differs from a record the filesystem takes
   for the same name is renamed to it. *)
let respell_to dir local record =
  let p = Filename.concat dir local and r = Filename.concat dir record in
  Names.escape record = record
  && Fs.same_entry p r
  &&
  (Fs.rename p r;
   Fs.fsync_dir dir;
   true)

(* 01 §2.8: whether every entry below [dir] is spelled as its record, or can
   be renamed to it. A handle's spelling is never its name. *)
let rec spelled_as_recorded t dir =
  List.for_all
    (fun local ->
      let p = Filename.concat dir local in
      match Fs.lstat_opt p with
        | Some { st_kind = S_DIR; _ } when Local_name.is_handle p ->
            spelled_as_recorded t p
        | _ when Names.is_internal_local local || Names.is_temp_name local ->
            true
        | Some { st_kind = S_DIR; _ } ->
            (match Local_name.folder_name p with
              | None -> true
              | Some r when r = local -> true
              | Some r ->
                  Option.bind (folder_id_at p) (fun id ->
                      Option.bind
                        (Fs.read_file_opt
                           (Local_name.reverse_entry ~folders:t.folders id))
                        Local_name.reverse_name)
                  = Some local
                  || respell_to dir local r)
            && spelled_as_recorded t p
        | Some { st_kind = S_REG; _ } when Local_name.is_handle p -> true
        | Some { st_kind = S_REG; _ } -> (
            match Option.bind (Fs.read_file_opt p) Manifest.decode with
              | Some m when m.name <> local -> respell_to dir local m.name
              | _ -> true)
        | _ -> true)
    (Fs.readdir dir)

(* The record holds the kind detected and the kind the walk settled on. *)
let settle_kind t =
  let detected = Name_kind.detect t.manifests in
  let key = Name_kind.to_string detected in
  match
    String.split_on_char ' '
      (Option.value ~default:"" (Fs.read_file_opt (checked_record t)))
  with
    | [k; settled] when k = key ->
        Option.value ~default:Name_kind.Unknown (Name_kind.of_string settled)
    | _ ->
        let settled =
          if detected = Unknown || spelled_as_recorded t t.manifests then
            detected
          else Unknown
        in
        Fs.durable_replace (checked_record t)
          (key ^ " " ^ Name_kind.to_string settled);
        settled

let name_kind t =
  match Atomic.get t.kind with
    | Some k -> k
    | None ->
        Mutex.protect t.kind_m (fun () ->
            match Atomic.get t.kind with
              | Some k -> k
              | None ->
                  let k =
                    try settle_kind t with Fail.E _ -> Name_kind.Unknown
                  in
                  Atomic.set t.kind (Some k);
                  k)

(* 01 §2.8: an entry [p] reached by [c] holds it by its spelling alone. *)
let spelled t p c =
  Filename.basename p = c
  &&
    match name_kind t with
    | Exact -> true
    | Preserving -> Fs.stored_name p = Some c
    | Unknown -> false

(* A listing gives the stored spelling, which is the name of a plain entry. *)
let listed_is_real t local =
  Names.escape local = local && name_kind t <> Unknown

(* 01 §2.8: an entry about to be kept under its record's name takes its
   spelling first, since APFS keeps the spelling of an entry a rename
   replaces. *)
let respell t p =
  if name_kind t = Preserving then (
    match Fs.stored_name p with
      | Some s when s <> Filename.basename p ->
          Fs.rename (Filename.concat (Filename.dirname p) s) p
      | _ -> ())

(* 01 §2.8: whether the folder at [p] holds the name [c], by its spelling on a
   known filesystem, else by its markers, else by its reverse entry, which a
   move writes before it renames the directory. *)
let folder_holds t p c st =
  if spelled t p c then `Yes
  else (
    match recorded_name t p st with
      | Some held when held <> c ->
          if reverse_leaf t p st = Some c then `Yes else `Held held
      | _ -> `Yes)

(* 01 §2.8: every component is checked against its record, so a name the
   filesystem takes for another's is absent. [`Clash held]: the leaf's place
   holds [held]. A file entry comes with its one read. *)
let rec locate_from ?(read = true) t dir = function
  | [] -> `Found (dir, `Other)
  | c :: rest -> (
      match Local_name.entry dir c with
        | _, None -> `Absent
        | p, Some ({ st_kind = S_DIR; _ } as st) -> (
            match folder_holds t p c st with
              | `Yes ->
                  if rest = [] then `Found (p, `Dir)
                  else locate_from ~read t p rest
              | `Held held -> if rest = [] then `Clash held else `Absent)
        | _, Some _ when rest <> [] -> `Absent
        | p, Some { st_kind = S_REG; _ } when (not read) && spelled t p c ->
            `Found (p, `Other)
        | p, Some { st_kind = S_REG; _ } -> (
            match Option.map Manifest.decode (Fs.read_file_opt p) with
              | Some (Some m) when m.name <> c -> `Clash m.name
              | Some (Some m) -> `Found (p, `File m)
              | Some None -> `Found (p, `Corrupt)
              | None -> `Absent)
        | p, Some _ -> `Found (p, `Other))

let locate t rel = locate_from t t.manifests (split rel)
let clash t rel = match locate t rel with `Clash held -> Some held | _ -> None
let clash_error = Names.name_clash

type file = [ `File of Manifest.t | `Corrupt | `Dir | `Absent ]

let file t rel : file =
  match locate t rel with
    | `Absent | `Clash _ -> `Absent
    | `Found (_, ((`Dir | `File _ | `Corrupt) as entry)) -> entry
    | `Found (p, `Other) -> (
        match Fs.lstat_opt p with
          | None -> `Absent
          | Some { st_kind = S_DIR; _ } -> `Dir
          | Some _ -> (
              match Option.map Manifest.decode (Fs.read_file_opt p) with
                | Some (Some m) -> `File m
                | Some None -> `Corrupt
                | None -> `Absent))

let manifest t rel = match file t rel with `File m -> Some m | _ -> None

let kind_located = function
  | `Found (_, `Dir) -> `Dir
  | `Found _ -> `File
  | `Absent | `Clash _ -> `Absent

let kind t rel =
  if rel = "" then `Dir
  else kind_located (locate_from ~read:false t t.manifests (split rel))

let child_kind t ~dir name = kind_located (locate_from ~read:false t dir [name])
let child_path = Local_name.child

let folder_id t rel =
  if rel = "" then Some Folder_id.root
  else (match locate t rel with `Found (p, _) -> folder_id_at p | _ -> None)

(* The real leaf held by the local name [local] in [dir]: its recorded name,
   since a listing may spell a stored name otherwise (01 §2.8), and for a
   folder the name its reverse entry gives, as {!locate} takes it. *)
let real_name t dir local =
  let p = Filename.concat dir local in
  if listed_is_real t local then Some local
  else (
    match Fs.lstat_opt p with
      | Some st -> (
          let leaf =
            match st.st_kind with
              | S_DIR -> (
                  match reverse_leaf t p st with
                    | Some n -> Some n
                    | None -> recorded_name t p st)
              | _ -> recorded_name t p st
          in
          match leaf with
            | Some name -> Some name
            | None when Local_name.is_handle p -> None
            | None -> Some local)
      | None -> None)

(* 01 §2.8: an escape handle already held by another real name refuses the
   second item as EXISTS. *)
let check_handle_at t rel p =
  if Local_name.is_handle p then (
    match real_name t (Filename.dirname p) (Filename.basename p) with
      | Some other when other <> Names.leaf_of rel ->
          Fail.raise_ Fail.Exists "%s: its local name is held by %S" rel other
      | _ -> ())

let check_handle t rel = check_handle_at t rel (path t rel)

(* Without [durable], a new directory waits for the caller's syncfs where that
   is a barrier.

   [id]: the leaf is that folder, whose marker may still record the name a move
   took it from; any folder its reverse entry puts here is too, as {!locate}
   takes it. *)
let make_dirs ?(durable = true) ?id t rel =
  let durable = durable || not Fs.syncfs_is_barrier in
  let rec go ?id rel =
    if rel <> "" then (
      go (Names.parent_of rel);
      let p = path t rel in
      match Fs.lstat_opt p with
        | Some ({ st_kind = S_DIR; _ } as st) -> (
            match folder_holds t p (Names.leaf_of rel) st with
              | `Held held when id = None || folder_id_at p <> id ->
                  clash_error rel held
              | `Held _ | `Yes -> ())
        | Some st -> (
            match recorded_name t p st with
              | Some held when held <> Names.leaf_of rel -> clash_error rel held
              | _ -> Fail.raise_ Fail.Exists "%s is a file" rel)
        | None ->
            let leaf = Names.leaf_of rel in
            Local_name.create p leaf (fun p ->
                check_handle_at t rel p;
                Fs.mkdir_p ~durable p;
                if Local_name.is_handle p then
                  write ~durable (name_marker p) leaf))
  in
  Fs.mkdir_p t.manifests;
  go ?id rel

let ensure_dirs ?durable t rel = make_dirs ?durable t rel

let is_own t rel =
  let leaf = Names.leaf_of rel in
  Fs.read_file_opt (own_marker (path t (Names.parent_of rel)) leaf) = Some leaf

let clear_own t rel =
  let dir = path t (Names.parent_of rel) in
  if Fs.release (own_marker dir (Names.leaf_of rel)) then Fs.fsync_dir dir

let set_own t rel =
  let leaf = Names.leaf_of rel in
  write (own_marker (path t (Names.parent_of rel)) leaf) leaf

let keeps_file t rel =
  let leaf = Names.leaf_of rel in
  Fs.read_file_opt (keep_marker (path t (Names.parent_of rel)) leaf) = Some leaf

let clear_file_keep t rel =
  let dir = path t (Names.parent_of rel) in
  if Fs.release (keep_marker dir (Names.leaf_of rel)) then Fs.fsync_dir dir

let set_file_keep t rel =
  let leaf = Names.leaf_of rel in
  write (keep_marker (path t (Names.parent_of rel)) leaf) leaf

let rec kept_above t rel =
  if rel = "" then None
  else (
    let parent = Names.parent_of rel in
    if Fs.exists (folder_keep_marker (path t parent)) then Some parent
    else kept_above t parent)

let is_kept t rel =
  kept_above t rel <> None
  || (kind t rel = `Dir && Fs.exists (folder_keep_marker (path t rel)))
  || (kind t rel <> `Dir && keeps_file t rel)

let keep_record t = Filename.concat t.root "keeps"
let keeps_recorded t = Fs.exists (keep_record t)
let clear_keep_record t = Fs.unlink_quiet (keep_record t)

(* 04 §2.3: the record goes first, so no marker exists without it; a
   staged-only file has no entry, and its marker waits for the promotion. *)
let set_keep t rel =
  let kind = kind t rel in
  if kind = `Absent && not (Fs.is_dir (path t (Names.parent_of rel))) then
    Fail.absent "%s: no such file or folder" rel;
  if not (keeps_recorded t) then Fs.durable_replace (keep_record t) "";
  match kind with
    | `Dir -> write (folder_keep_marker (path t rel)) ""
    | `File | `Absent -> set_file_keep t rel

(* The marker belongs to the entry only when it records the entry's leaf. *)
let file_id t rel =
  let leaf = Names.leaf_of rel in
  match Fs.read_file_opt (fid_marker (path t (Names.parent_of rel)) leaf) with
    | Some body
      when String.length body = 33 + String.length leaf
           && body.[32] = '\n'
           && String.sub body 33 (String.length leaf) = leaf ->
        let id = String.sub body 0 32 in
        if Names.valid_file_id id then Some id else None
    | _ -> None

let set_file_id ?durable t rel id =
  let leaf = Names.leaf_of rel in
  write ?durable
    (fid_marker (path t (Names.parent_of rel)) leaf)
    (id ^ "\n" ^ leaf);
  with_fid_index t (fun idx -> Fid_index.set idx id rel)

let ensure_file_id ?durable t rel =
  match file_id t rel with
    | Some id -> id
    | None ->
        let id = Ids.token () in
        set_file_id ?durable t rel id;
        id

let clear_file_id t rel =
  Option.iter
    (fun id -> with_fid_index t (fun idx -> Fid_index.remove idx id ~path:rel))
    (file_id t rel);
  let dir = path t (Names.parent_of rel) in
  if Fs.release (fid_marker dir (Names.leaf_of rel)) then Fs.fsync_dir dir

let move_fid_subtree t ~src ~dst =
  with_fid_index t (fun idx -> Fid_index.move_subtree idx ~src ~dst)

(* 01 §2.8: linked into place without replacing an entry this did not look at.
   The entry a case-only move takes from [moving] is its own. *)
let place ~durable ?moving t rel body =
  let p = path t rel and leaf = Names.leaf_of rel in
  let dir = Filename.dirname p in
  let tmp =
    Fs.write_temp ~sync:(durable || not Fs.syncfs_is_barrier) dir body
  in
  let link p =
    check_handle_at t rel p;
    match Fs.rename_noreplace tmp p with
      | () -> ()
      | exception Fail.E { kind = Exists; _ } -> (
          match Option.bind (Fs.lstat_opt p) (recorded p) with
            | Some held when held <> leaf && Some held <> moving ->
                clash_error rel held
            | _ ->
                respell t p;
                Fs.rename tmp p)
  in
  (try Local_name.create p leaf link
   with e ->
     Fs.unlink_quiet tmp;
     raise e);
  if durable then Fs.fsync_dir dir

(* Every write stamps the recorded name; a path keeps its file id across
   replacements. *)
let write_entry ?(durable = true) ?moving ?(own = false) t rel (m : Manifest.t)
    =
  ensure_dirs ~durable t (Names.parent_of rel);
  check_handle t rel;
  let m = Manifest.rename m (Names.leaf_of rel) in
  if not own then clear_own t rel;
  place ~durable ?moving t rel m.body;
  ignore (ensure_file_id ~durable t rel);
  if own then set_own t rel;
  touch t rel

let write_file ?durable ?own t rel m = write_entry ?durable ?own t rel m

(* Only the entry recording this name: never another the filesystem takes it
   for (pitfall A-8.10). *)
let remove_file t rel =
  clear_own t rel;
  clear_file_keep t rel;
  (match locate t rel with
    | `Found (p, _) -> if Fs.release p then Fs.fsync_dir (Filename.dirname p)
    | `Absent | `Clash _ -> ());
  clear_file_id t rel

let md5_hex s = Digest.to_hex (Digest.string s)

let removed_record t rel =
  Filename.concat t.by_path (md5_hex (t.key_prefix ^ rel))

let reverse_entry t id = Local_name.reverse_entry ~folders:t.folders id

let write_reverse ?durable t rel id =
  match if rel = "" then None else folder_id t (Names.parent_of rel) with
    | Some parent when not (Folder_id.is_root id) ->
        Fs.mkdir_p t.folders;
        write_if_changed ?durable (reverse_entry t id)
          (Yojson.Safe.to_string
             (`Assoc
                [
                  ("parent", `String (Folder_id.to_string parent));
                  ("name", `String (Names.leaf_of rel));
                ]))
    | _ -> ()

let write_removed ?durable t rel id =
  Fs.mkdir_p t.by_path;
  write_if_changed ?durable (removed_record t rel) (Folder_id.to_string id)

(* 04 §4.9 [replace]: the directory chain, the name marker, the folder marker,
   the removed-id record, and the reverse entry with the leaf of [rel]. *)
let replace_folder ?durable t rel id =
  if rel <> "" then (
    make_dirs ?durable ~id t rel;
    let p = path t rel in
    let leaf = Names.leaf_of rel in
    if Local_name.is_handle p then
      write_if_changed ?durable (name_marker p) leaf
    else respell t p;
    write_if_changed ?durable (dir_marker p)
      (Folder.marker_body { name = leaf; id });
    write_removed ?durable t rel id;
    write_reverse ?durable t rel id)

(* A lookup never mints; [record] answers what changed. *)
let record_folder ?durable ?(on_other = `Replace) t rel id =
  match (Fs.lstat_opt (path t rel), folder_id t rel) with
    | Some { st_kind = S_DIR; _ }, Some held when Folder_id.equal held id ->
        replace_folder ?durable t rel id;
        `Same
    | Some { st_kind = S_DIR; _ }, Some held -> (
        match on_other with
          | `Keep -> `Held held
          | `Replace ->
              replace_folder ?durable t rel id;
              `Replaced held)
    | _ ->
        replace_folder ?durable t rel id;
        `Changed

let mkdir_without_id t rel = ensure_dirs t rel

let remove_folder t rel =
  Atomic.incr t.folders_moved;
  move_fid_subtree t ~src:rel ~dst:None;
  match locate t rel with
    | `Found (p, _) ->
        Fs.rm_rf p;
        Fs.fsync_dir (Filename.dirname p)
    | `Absent | `Clash _ -> ()

let lookup_id_removed t rel =
  match folder_id t rel with
    | Some id -> Some id
    | None ->
        Option.bind
          (Fs.read_file_opt (removed_record t rel))
          (fun s -> Folder_id.of_string (String.trim s))

let key_of_id t id =
  if Folder_id.is_root id then Some ""
  else (
    let rec climb id seen acc =
      if Folder_id.is_root id then Some (String.concat "/" acc)
      else if List.exists (Folder_id.equal id) seen then None
      else (
        match
          Option.bind
            (Fs.read_file_opt (reverse_entry t id))
            (fun b -> try Some (Yojson.Safe.from_string b) with _ -> None)
        with
          | Some (`Assoc f) -> (
              match (List.assoc_opt "parent" f, List.assoc_opt "name" f) with
                | Some (`String p), Some (`String n) -> (
                    match Folder_id.of_string p with
                      | Some pid -> climb pid (id :: seen) (n :: acc)
                      | None -> None)
                | _ -> None)
          | _ -> None)
    in
    match climb id [] [] with
      | Some path
        when match folder_id t path with
               | Some x -> Folder_id.equal x id
               | None -> false ->
          Some path
      | _ -> None)

let whereabouts t rel =
  match folder_id t rel with
    | Some id -> `Live id
    | None -> (
        match lookup_id_removed t rel with
          | Some id -> (
              match key_of_id t id with
                | Some at -> `Moved (id, at)
                | None -> `Removed id)
          | None -> `Unknown)

(* A rename of the entry at [src] to [dst], under the handle of [dst] when the
   filesystem refuses its name. *)
let rename_into t ~src ~dst =
  let s = path t src in
  Local_name.create (path t dst) (Names.leaf_of dst) (fun d ->
      check_handle_at t dst d;
      Fs.rename s d)

(* The one routine that moves a folder: directory, name marker, folder
   marker's name, removed-id record and reverse entry together. The reverse
   entry goes first, so a crash before the marker is rewritten leaves the folder
   found at its new place (see [locate]). *)
let move_folder t ~src ~dst =
  ensure_dirs t (Names.parent_of dst);
  check_handle t dst;
  (* A case-only rename reaches the folder itself, and is done in place. *)
  if not (Fs.same_entry (path t src) (path t dst)) then
    Option.iter (clash_error dst) (clash t dst);
  Atomic.incr t.folders_moved;
  let id = folder_id t src in
  Option.iter
    (fun id ->
      write_removed t dst id;
      write_reverse t dst id)
    id;
  (try rename_into t ~src ~dst
   with e ->
     let bt = Printexc.get_raw_backtrace () in
     Option.iter (write_reverse t src) id;
     Printexc.raise_with_backtrace e bt);
  move_fid_subtree t ~src ~dst:(Some dst);
  Fs.fsync_dir (Filename.dirname (path t src));
  Fs.fsync_dir (Filename.dirname (path t dst));
  let p = path t dst and leaf = Names.leaf_of dst in
  if Local_name.is_handle p then write (name_marker p) leaf
  else Fs.unlink_quiet (name_marker p);
  Option.iter (fun id -> replace_folder t dst id) id;
  touch t dst

(* The file id goes first, so the destination entry is never written under
   another id; a staged-only file has a marker and no entry. *)
let move_file t ~src ~dst =
  let fid = file_id t src in
  ensure_dirs t (Names.parent_of dst);
  (match fid with
    | Some id -> set_file_id t dst id
    | None -> clear_file_id t dst);
  (match manifest t src with
    | Some m when Fs.same_entry (path t src) (path t dst) ->
        (* A case-only rename: the entry is renamed in place. *)
        let own = is_own t src and kept = keeps_file t src in
        Fs.rename (path t src) (path t dst);
        write_entry ~own ~moving:(Names.leaf_of src) t dst m;
        clear_own t src;
        if kept then (
          set_file_keep t dst;
          clear_file_keep t src)
    | Some m ->
        let own = is_own t src and kept = keeps_file t src in
        write_file ~own t dst m;
        if kept then set_file_keep t dst else clear_file_keep t dst;
        remove_file t src
    | None -> (
        if keeps_file t src then set_file_keep t dst;
        clear_file_keep t src;
        match Fs.lstat_opt (path t src) with
          | Some _ -> rename_into t ~src ~dst
          | None -> ()));
  clear_file_id t src

type child = {
  name : string;
  kind : [ `Dir of Folder_id.t option | `File of Manifest.t ];
}

let list t rel =
  let dir = path t rel in
  match Fs.readdir_opt dir with
    | None -> []
    | Some names ->
        List.filter_map
          (fun local ->
            if Names.is_internal_local local || Names.is_temp_name local then
              None
            else (
              let p = Filename.concat dir local in
              match Fs.lstat_opt p with
                | Some { st_kind = S_DIR; _ } ->
                    Option.map
                      (fun name -> { name; kind = `Dir (folder_id_at p) })
                      (real_name t dir local)
                | Some { st_kind = S_REG; _ } -> (
                    match Option.bind (Fs.read_file_opt p) Manifest.decode with
                      | Some m -> Some { name = m.name; kind = `File m }
                      | None -> None)
                | _ -> None))
          names

let iter_chunks t f =
  (* An entry that cannot be read only leaves its chunks unnamed. *)
  let readable read p =
    try read p with Unix.Unix_error _ | Fail.E _ -> None
  in
  let rec walk dir =
    List.iter
      (fun local ->
        if not (Names.is_internal_local local || Names.is_temp_name local) then (
          Stop.check ();
          let p = Filename.concat dir local in
          match readable Fs.lstat_opt p with
            | Some { st_kind = S_DIR; _ } -> walk p
            | Some { st_kind = S_REG; _ } ->
                Option.iter
                  (fun m ->
                    match Manifest.keys m with
                      | keys -> List.iter f keys
                      | exception Fail.E _ -> ())
                  (Option.bind (readable Fs.read_file_opt p) Manifest.decode)
            | _ -> ()))
      (Option.value ~default:[] (readable Fs.readdir_opt dir))
  in
  walk t.manifests

(* A folder's files are remembered under its stamp, since adding, removing or
   replacing one is a rename in the folder.

   A subfolder's name rests on its own records, resolved each time. *)
let names_at t dir =
  let locals () =
    List.filter
      (fun local ->
        not (Names.is_internal_local local || Names.is_temp_name local))
      (Option.value ~default:[] (Fs.readdir_opt dir))
  in
  let read () =
    List.filter_map
      (fun local ->
        match Fs.lstat_opt (Filename.concat dir local) with
          | Some { st_kind = S_DIR; _ } -> Some (Subfolder local)
          | Some _ -> Some (File_name (real_name t dir local))
          | None -> None)
      (locals ())
  in
  let listed =
    if name_kind t <> Unknown then List.map (fun l -> Subfolder l) (locals ())
    else (
      match Fs.lstat_opt dir with
        | Some ({ st_kind = S_DIR; _ } as st) ->
            Stat_memo.find_or_read t.listings dir st read
        | _ -> read ())
  in
  List.filter_map
    (function
      | File_name name -> name | Subfolder local -> real_name t dir local)
    listed

let names t rel = names_at t (path t rel)

let is_keep_marker local =
  local = ".tsync-keep" || String.starts_with ~prefix:".tsync-keep-" local

(* Whether it removed any marker. *)
let rec clear_keeps t rel =
  match kind t rel with
    | `File | `Absent ->
        let had = keeps_file t rel in
        clear_file_keep t rel;
        had
    | `Dir -> clear_folder_keeps t rel (path t rel)

and clear_folder_keeps t rel dir =
  let markers =
    List.filter is_keep_marker (Option.value ~default:[] (Fs.readdir_opt dir))
  in
  List.iter (fun n -> Fs.unlink_quiet (Filename.concat dir n)) markers;
  if markers <> [] then Fs.fsync_dir dir;
  List.fold_left
    (fun removed name ->
      child_kind t ~dir name = `Dir
      && clear_folder_keeps t (Names.join rel name) (child_path dir name)
      || removed)
    (markers <> []) (names_at t dir)

(* A staged-only file's marker counts: it has no entry for {!kept_files}. *)
let any_keep_marker t rel =
  let rec within ~resolved dir =
    let locals = Option.value ~default:[] (Fs.readdir_opt dir) in
    List.exists is_keep_marker locals
    || resolved
       && List.exists
            (fun name ->
              child_kind t ~dir name = `Dir
              && within ~resolved (child_path dir name))
            (names_at t dir)
  in
  within ~resolved:(kind t rel = `Dir) (path t rel)

(* 04 §2.3: a folder's marker keeps every file beneath it. Only names are read,
   and a file's marker only in a folder that holds some. *)
let kept_files t rel =
  let rec walk rel dir inherited acc =
    let locals = Option.value ~default:[] (Fs.readdir_opt dir) in
    let inherited = inherited || List.mem ".tsync-keep" locals in
    let file_markers =
      List.exists (String.starts_with ~prefix:".tsync-keep-") locals
    in
    List.fold_left
      (fun acc name ->
        let p = Names.join rel name in
        match child_kind t ~dir name with
          | `Dir -> walk p (child_path dir name) inherited acc
          | `File when inherited || (file_markers && keeps_file t p) -> p :: acc
          | `File | `Absent -> acc)
      acc (names_at t dir)
  in
  match kind t rel with
    | `Dir -> walk rel (path t rel) (kept_above t rel <> None) []
    | `File -> if is_kept t rel then [rel] else []
    | `Absent -> []

let local_dir_times dir =
  try Fs.times dir
  with Fail.E { kind = Absent; _ } -> { Fs.mtime = 0; created = 0 }

let dir_times t rel = local_dir_times (path t rel)

(* 04 §4.9 [rebuild]: re-derive every reverse entry from the markers; a folder
   without a marker cuts its subtree's chain. *)
let rebuild_index t =
  let written = Hashtbl.create 1024 in
  let rec walk rel =
    List.iter
      (fun c ->
        match c.kind with
          | `Dir (Some id) ->
              let r = Names.join rel c.name in
              write_reverse ~durable:false t r id;
              Hashtbl.replace written (Folder_id.to_string id) ();
              walk r
          | `Dir None | `File _ -> ())
      (list t rel)
  in
  walk "";
  List.iter
    (fun n ->
      if
        n <> "by-path"
        && (not (Names.is_temp_name n))
        && not (Hashtbl.mem written n)
      then ignore (Fs.release (Filename.concat t.folders n)))
    (Fs.readdir t.folders)

let forget_subtree t rel =
  let rec walk rel =
    List.iter
      (fun c ->
        match c.kind with
          | `Dir _ -> walk (Names.join rel c.name)
          | `File _ -> ())
      (list t rel);
    Fs.unlink_quiet (dir_marker (path t rel))
  in
  walk rel;
  Fs.unlink_quiet (removed_record t rel)

let sweep_removed_records t ~older_than =
  List.iter
    (fun n ->
      let p = Filename.concat t.by_path n in
      match
        ( Fs.lstat_opt p,
          Option.bind (Fs.read_file_opt p) (fun s ->
              Folder_id.of_string (String.trim s)) )
      with
        | Some st, Some id
          when Unix.gettimeofday () -. st.st_mtime > older_than
               && key_of_id t id = None ->
            ignore (Fs.release p)
        | _ -> ())
    (Fs.readdir t.by_path)

(* 04 §4.10 step 8: one flush instead of a fsync per marker. *)
let file_ids_record t = Filename.concat t.root "file-ids-complete"

(* Once a pass completed, every write path gives an id, so later starts skip it
   (04 §4.10 step 8). *)
let backfill_file_ids t =
  if Fs.exists (file_ids_record t) then 0
  else begin
    let minted = ref 0 and touched = Hashtbl.create 64 in
    let rec walk rel =
      let dir = path t rel in
      List.iter
        (fun local ->
          if not (Names.is_internal_local local || Names.is_temp_name local)
          then (
            match
              (Fs.lstat_opt (Filename.concat dir local), real_name t dir local)
            with
              | Some { st_kind = S_DIR; _ }, Some name ->
                  walk (Names.join rel name)
              | Some { st_kind = S_REG; _ }, Some leaf ->
                  let r = Names.join rel leaf in
                  if file_id t r = None then (
                    set_file_id ~durable:false t r (Ids.token ());
                    Hashtbl.replace touched dir ();
                    incr minted)
              | _ -> ()))
        (Option.value ~default:[] (Fs.readdir_opt dir))
    in
    walk "";
    (* Every marker is on disk before the record says the pass completed. *)
    Hashtbl.iter (fun dir () -> Fs.fsync_dir dir) touched;
    Fs.durable_replace (file_ids_record t) "";
    !minted
  end

(* Every marker, a staged-only file's included: those have no entry to list. *)
let scan_file_ids t =
  let idx = Fid_index.create () in
  let rec walk rel =
    let dir = path t rel in
    List.iter
      (fun local ->
        if String.starts_with ~prefix:".tsync-fid-" local then (
          match Fs.read_file_opt (Filename.concat dir local) with
            | Some body when String.length body > 33 && body.[32] = '\n' ->
                let id = String.sub body 0 32 in
                let leaf = String.sub body 33 (String.length body - 33) in
                if Names.valid_file_id id && Names.valid_leaf leaf then
                  Fid_index.set idx id (Names.join rel leaf)
            | _ -> ()))
      (Option.value ~default:[] (Fs.readdir_opt dir));
    List.iter
      (fun c ->
        match c.kind with
          | `Dir _ -> walk (Names.join rel c.name)
          | `File _ -> ())
      (list t rel)
  in
  walk "";
  idx

(* Pitfall A-11.19: a failed build returns to [Unbuilt], so the next caller
   starts another; its waiters see its error once. *)
let start_fid_build t =
  let action =
    Mutex.protect t.by_fid_m (fun () ->
        match !(t.by_fid) with
          | Unbuilt ->
              let b =
                { pending = Queue.create (); ready = Rt.Promise.create () }
              in
              t.by_fid := Building b;
              `Start b
          | Building b -> `Wait b.ready
          | Ready _ | Saved _ -> `Done)
  in
  (match action with
    | `Start ({ pending; ready } : building) -> (
        (* Pitfall C-7.10: whatever raises, from the walk to the replay of the
           changes made meanwhile or the spawn itself, ends this build. *)
        let failed e =
          Log.warn "cannot build the file-id index: %s" (Printexc.to_string e);
          Mutex.protect t.by_fid_m (fun () -> t.by_fid := Unbuilt);
          ignore (Rt.Promise.try_resolve_result ready (Error e))
        in
        let build () =
          let idx = scan_file_ids t in
          Mutex.protect t.by_fid_m (fun () ->
              Queue.iter (fun f -> f idx) pending;
              t.by_fid := Ready (compact_fid_index t idx))
        in
        try
          Rt.spawn ~name:"file-id index" (fun () ->
              match build () with
                | () -> ignore (Rt.Promise.try_resolve ready ())
                | exception e -> failed e)
        with e ->
          failed e;
          raise e)
    | _ -> ());
  match action with
    | `Start { ready; _ } | `Wait ready -> Some ready
    | `Done -> None

(* The base file goes before any marker can change, so it never lacks an
   entry. *)
let load_file_ids t =
  let file = fid_snapshot t in
  let unbuilt () =
    Mutex.protect t.by_fid_m (fun () ->
        match !(t.by_fid) with Unbuilt -> true | _ -> false)
  in
  let mapped =
    if Sys.file_exists file && unbuilt () then Fid_index.map file else None
  in
  if Fs.release file then Fs.fsync_dir t.root;
  let installed =
    Option.fold mapped ~none:false ~some:(fun idx ->
        Mutex.protect t.by_fid_m (fun () ->
            match !(t.by_fid) with
              | Unbuilt ->
                  t.by_fid := Ready idx;
                  true
              | _ -> false))
  in
  if not installed then ignore (start_fid_build t)

let save_file_ids t =
  Mutex.protect t.by_fid_m (fun () ->
      match !(t.by_fid) with
        | Ready idx | Saved idx ->
            Fid_index.write idx (fid_snapshot t);
            t.by_fid := Saved idx
        | _ -> ())

let await_file_ids t = Option.iter Rt.Promise.await (start_fid_build t)

let path_of_file_id t id =
  await_file_ids t;
  let lookup () =
    Mutex.protect t.by_fid_m (fun () ->
        match !(t.by_fid) with
          | Ready idx | Saved idx -> Fid_index.find idx id
          | Unbuilt | Building _ -> None)
  in
  match lookup () with Some p when file_id t p = Some id -> Some p | _ -> None
