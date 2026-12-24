(** An immutable set of chunk keys on disk, for beliefs about millions of chunks
    that are rarely asked: {!build} once, then {!mem}. The keys are read through
    a private mapping, so they are the kernel's to page out, and the file is
    already removed: nothing outlives the process. *)

type t

(** The keys [iter] hands out, repeats included, through temporary files in
    [dir]. Holds a sixteenth of them in memory at a time. *)
val build : dir:string -> ((Chunk_key.t -> unit) -> unit) -> t

(** Safe from any thread. *)
val mem : t -> Chunk_key.t -> bool

val cardinal : t -> int
