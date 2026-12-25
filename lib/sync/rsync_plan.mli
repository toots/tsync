(** Rsync's decision (spec 05 §4.5): what to do with one entry, from the facts
    gathered about its source and its target. Pure. *)

open Tsync_core

type side = Local | Domain

(** A local file's content as rsync compares it. *)
type local =
  | Link of string  (** a symlink and its target *)
  | Hashed of Chunk_key.t list
      (** chunk keys, cut at the manifest's chunk size it is compared with *)
  | Unhashed

type source =
  | Missing
  | Dir
  | Special
  | File of local * Fs.times
  | Key of Manifest.t

type target =
  | Absent of side
  | Dir_at of side
  | File_at of local * Fs.times
  | Key_at of Manifest.t

type skip =
  | Source_missing
  | Source_not_a_file
  | Target_not_a_dir
  | Target_is_dir
  | Not_in_domain
  | Under_skipped  (** inside a folder that was skipped *)
  | Unpublished  (** this client's edit of it is not published yet *)

type decision =
  | Skip of skip
  | Make_dir of side
  | Identical
  | Retime_in_domain of Manifest.t
      (** the target's content with the source's times, installed *)
  | Retime_local of Fs.times  (** the source's times, set on the local file *)
  | Copy_manifest of Manifest.t
  | Rename_in_domain of Manifest.t
  | Upload of [ `Fresh | `Replacing ]
  | Assemble of Manifest.t
  | Patch_local of Manifest.t * int list  (** the chunk indices that differ *)

val decide : move:bool -> source -> target -> decision

(** Whether the source is dropped after the decision ran. *)
val disposes : move:bool -> decision -> bool

val skip_name : skip -> string

(** One end of an rsync: a local path (absolute), or a path in the domain. *)
type endpoint = { side : side; path : string }

type report = {
  copied : int;
      (** uploads, manifest copies, renames, assembled, patched and retimed
          files *)
  identical : int;
  skipped : (string * string) list;  (** path and why *)
  dirs : int;
  failed : (string * string) list;  (** path and reason *)
  bytes_moved : int;
  planned : (string * decision) list;  (** every entry's decision, in order *)
  unpublished : string list;
      (** edits of this client under a domain source, not copied *)
  uncommitted : int;
      (** changes made and not committed when the run was interrupted *)
  cancelled : bool;
}

val describe : decision -> string
