(** Values read from the filesystem, remembered by path while the entry they
    were read from keeps its inode, mtime and ctime. The caller guarantees that
    every change the value depends on moves that stamp: {!Mirror} uses one per
    kind of record it reads.

    An entry changed within the clock's grain is never remembered, and nothing
    is remembered on a network filesystem, whose times another host's clock
    sets. *)

type 'a t

(** [budget] bounds the summed [weight] of what is held, one per entry by
    default.

    [root] is where the entries live, checked once for a network filesystem. *)
val create : ?weight:('a -> int) -> budget:int -> root:string -> unit -> 'a t

(** The value remembered for [path] under the stamp of [st], the caller's lstat
    of the entry it rests on, else [read ()]. *)
val find_or_read : 'a t -> string -> Unix.LargeFile.stats -> (unit -> 'a) -> 'a
