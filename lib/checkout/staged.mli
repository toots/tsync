(** The staged tree (spec 04 §2.5–2.6): unpublished local writes, the only copy
    of that data, in a tree the cache cap, eviction and resync cannot address.
*)

open Tsync_core

(** Where chunk [i] of an edit comes from: the base's chunk, a hole, or bytes of
    a staged body at an offset. *)
type slot = Inherit | Zero | Staged of { body : string; off : int }

(** [h1]: the body's whole-file digest, the key's [content_id] (04 §2.5). *)
type content =
  | Slots of slot array
  | Whole of { body : string; h1 : string option }

(** A local mutation always produces [Owed]; [Uploaded] carries the manifest the
    upload built, whose chunks the main holds. *)
type state = Owed | Uploaded of Manifest.t

type edit = {
  name : string;
  size : int;  (** authoritative *)
  times : Fs.times;
  chunk_size : int;
  content : content;
  state : state;
}

(** Version 3 JSON. *)
val encode : edit -> string

(** [None] for a body that must be set aside (unparseable, or a newer version).
*)
val decode : string -> edit option

type t

val create : cache_root:string -> Domain_name.t -> t
val manifest_path : t -> string -> string
val body_path : t -> string -> string
val whole_path : t -> string -> string
val read : t -> string -> [ `Edit of edit | `Absent | `Unparseable ]

(** 01 §2.8: the name the staged edit at a path's place records, when the local
    filesystem takes the path's leaf for that other name. *)
val clash : t -> string -> string option

val edit : t -> string -> edit option

(** Whether a staged manifest records the path, without decoding its slots: one
    that would not decode may answer [true]. *)
val holds : t -> string -> bool

(** Replace the staged manifest of a path ([durable] by default). EXISTS when
    the filesystem takes the path for one another edit records. *)
val write : ?durable:bool -> t -> string -> edit -> unit

val remove : t -> string -> unit

(** Every file of the tree: decodable edits with their paths, and files that do
    not decode (to be set aside), each with its own path and the path of the
    file it stood for (04 §2.5). *)
val fold :
  t ->
  ('a -> [ `Edit of string * edit | `Bad of string * string ] -> 'a) ->
  'a ->
  'a

val edits : t -> (string * edit) list

(** The edits at [dir] and beneath it, reading only its part of the tree. *)
val edits_under : t -> string -> (string * edit) list

(** The edits of files directly in folder [dir]. *)
val edits_in : t -> string -> (string * edit) list

(** Move a staged manifest, stamping the new leaf. *)
val move : t -> src:string -> dst:string -> unit

val bodies_named : edit -> string list

(** The slots of a chunked edit. *)
val slots : edit -> slot array

val is_set_aside_name : string -> bool

(** The free set-aside name for the staged manifest at [p], in its directory. *)
val set_aside_path : string -> string

val new_body_id : unit -> string

(** Open a body read-write, creating it exclusively when [create]. *)
val open_body : ?create:bool -> t -> string -> Unix.file_descr

(** The byte length on disk, -1 when absent. *)
val body_size : t -> string -> int

val body_links : t -> string -> int

(** At most [len] bytes of a whole body from [off], fewer past its end, read by
    position. *)
val read_whole : t -> string -> off:int -> len:int -> Bigstring.t

(** [read_whole] as a read-only view of the file, except on a network mount or
    on Windows. *)
val map_whole : t -> string -> off:int -> len:int -> Bigstring.t

(** Bytes of a body, zeros past its end; CORRUPT when the body is missing. *)
val read_body : t -> string -> off:int -> len:int -> Bigstring.t

val write_body_at : Unix.file_descr -> off:int -> Bigstring.t -> unit
