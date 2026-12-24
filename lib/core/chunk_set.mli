(** A set of chunk keys held as 16 packed bytes each, by shard: what a memo of
    millions of chunks costs is their digests, not a heap string and a table
    entry apiece. Not synchronised: its owner's lock covers it. *)

type t

(** A key's 16 bytes, which sort as the key does. *)
val pack : Chunk_key.t -> Bytes.t

(** The length of {!pack}'s answer. *)
val width : int

(** Past [max] keys (default 8 million, about 200 MB) the set empties itself and
    calls [on_overflow], so what a memo derives from it is reset with it. *)
val create : ?max:int -> ?on_overflow:(unit -> unit) -> unit -> t

val mem : t -> Chunk_key.t -> bool
val add : t -> Chunk_key.t -> unit
val remove : t -> Chunk_key.t -> unit

(** A shard's place among the 4096, from its three hex digits. *)
val shard_index : string -> int

(** Removes every key of a shard, named by its three hex digits. *)
val clear_shard : t -> string -> unit

val clear : t -> unit

(** Every key, shard by shard. *)
val elements : t -> Chunk_key.t list

val cardinal : t -> int
