(** The local mirror of a domain's namespace (spec 04 §2.3–2.4, §4.1, §4.9): one
    manifest file per published file and one directory per folder, filed by real
    path with escape handles, plus the folder-id index.

    Only the owner writes it; other processes may read entries, which are only
    ever replaced by rename. *)

open Tsync_core

type t

(** [kind] fixes the filesystem's kind (01 §2.8) instead of detecting it at the
    first lookup. *)
val create : ?kind:Name_kind.t -> cache_root:string -> Domain_name.t -> t

(** [<cache_root>/<domain>]. *)
val root : t -> string

(** The local path of a domain-relative path, escaped component by component. *)
val path : t -> string -> string

type file = [ `File of Manifest.t | `Corrupt | `Dir | `Absent ]

val file : t -> string -> file
val manifest : t -> string -> Manifest.t option
val kind : t -> string -> [ `Dir | `File | `Absent ]

(** {!kind} of a child of a folder {!kind} finds, from that folder's {!path}
    [dir]: a walk resolves each folder once, not each child from the root. *)
val child_kind : t -> dir:string -> string -> [ `Dir | `File | `Absent ]

(** The {!path} of a child, from its folder's. *)
val child_path : string -> string -> string

(** 01 §2.8: the name the entry at a path's place records, when the local
    filesystem takes the path's leaf for that other name. *)
val clash : t -> string -> string option

(** The folder id held at a path: [.tsync-root] for the root, the marker's id
    otherwise. Never mints. *)
val folder_id : t -> string -> Folder_id.t option

(** Create the missing folders of a path, escaped, with name markers. *)
val ensure_dirs : ?durable:bool -> t -> string -> unit

(** Replace a file entry with a manifest recording the path's leaf. [own] says
    this client stored it (the own marker, 04 §2.3). [durable] defaults to true.
    EXISTS when the escape handle is held by another name, or when the
    filesystem takes the leaf for a name another entry records (a name clash).
*)
val write_file : ?durable:bool -> ?own:bool -> t -> string -> Manifest.t -> unit

(** Removes the entry, then its file id. *)
val remove_file : t -> string -> unit

(** The file id of the file at a path (01 §2.7, 04 §2.3); never writes. *)
val file_id : t -> string -> string option

(** The current path of a file id; verified against the marker. *)
val path_of_file_id : t -> string -> string option

(** 04 §2.3, §4.10 step 8: the file-id index from its snapshot, which is
    removed; else its build starts in the background. *)
val load_file_ids : t -> unit

(** The index into its snapshot, at a clean stop; the next marker change removes
    it. *)
val save_file_ids : t -> unit

(** Until the index is built; starts the build if nothing has. *)
val await_file_ids : t -> unit

(** The path's file id, minted and recorded when it has none: for an entry first
    occupying a path, including a staged-only file. *)
val ensure_file_id : ?durable:bool -> t -> string -> string

(** Give a file id to every file entry without one (04 §4.10); how many. *)
val backfill_file_ids : t -> int

val is_own : t -> string -> bool

(** Record a folder with an id: directory, markers, removed-id record and
    reverse entry. With [on_other = `Keep] an id already held is kept. *)
val record_folder :
  ?durable:bool ->
  ?on_other:[ `Keep | `Replace ] ->
  t ->
  string ->
  Folder_id.t ->
  [ `Same | `Changed | `Replaced of Folder_id.t | `Held of Folder_id.t ]

(** A folder without an id (created under an op before its mkdir arrives). *)
val mkdir_without_id : t -> string -> unit

val remove_folder : t -> string -> unit

(** How many folders were moved or removed since [create]. *)
val folders_moved : t -> int

(** Move a folder with every record that names it. *)
val move_folder : t -> src:string -> dst:string -> unit

(** Move a file entry, its own marker, its file id and its recorded name; a
    staged-only file's id moves too. *)
val move_file : t -> src:string -> dst:string -> unit

type child = {
  name : string;
  kind : [ `Dir of Folder_id.t option | `File of Manifest.t ];
}

(** Real names; internal leaves, temporaries and undecodable entries skipped. *)
val list : t -> string -> child list

(** Every chunk named by the manifests held, as often as they name it; an
    undecodable entry is skipped. Reads every manifest, so it runs in the
    background, and ends with [Stopping] on a stop. *)
val iter_chunks : t -> (Chunk_key.t -> unit) -> unit

(** The real names of {!list}, decoding a manifest only behind an escape handle;
    an undecodable entry is not skipped. *)
val names : t -> string -> string list

(** The time the folder's set of children last changed here. *)
val dir_times : t -> string -> Fs.times

(** {!dir_times} of a folder by its {!path}. *)
val local_dir_times : string -> Fs.times

(** The live id, else the id last removed from this path. *)
val lookup_id_removed : t -> string -> Folder_id.t option

(** The current path of an id through the reverse entries, verified against the
    forward marker; a cycle or a stale entry answers nothing. *)
val key_of_id : t -> Folder_id.t -> string option

val whereabouts :
  t ->
  string ->
  [ `Live of Folder_id.t
  | `Moved of Folder_id.t * string
  | `Removed of Folder_id.t
  | `Unknown ]

(** 04 §2.3 keep markers. [set_keep] marks a folder or a file; [clear_keeps]
    removes the markers at and beneath a path, saying whether there were any;
    [kept_above] is the nearest folder strictly above a path that keeps it;
    [kept_files] lists the kept files at or beneath a path. *)
val set_keep : t -> string -> unit

(** The keep record (04 §2.3): absent means no keep marker exists. *)
val keeps_recorded : t -> bool

val clear_keep_record : t -> unit
val clear_keeps : t -> string -> bool

(** Whether any keep marker exists at or beneath a folder, a staged-only file's
    included. *)
val any_keep_marker : t -> string -> bool

val kept_above : t -> string -> string option
val is_kept : t -> string -> bool
val kept_files : t -> string -> string list

(** The paths written, or moved into, since the last call: what the keep pass
    looks at after a change. Recording starts at the first call, which answers
    nothing. *)
val take_touched : t -> string list

(** Re-derive the reverse entries from the markers. *)
val rebuild_index : t -> unit

(** Remove every folder marker under a subtree and the path's removed-id record.
*)
val forget_subtree : t -> string -> unit

val sweep_removed_records : t -> older_than:float -> unit
