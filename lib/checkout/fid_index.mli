(** File id → path (04 §2.3): a sorted base file read through a read-only
    mapping, and the changes since it was written, in memory. The mirror owns
    one, creates it with {!create} or {!map}, applies every marker change with
    {!set}, {!remove} and {!move_subtree}, and writes a new base with {!write}
    when {!changes} grows and at a clean stop. A base file is never modified. *)

type t

(** An empty index, with no base. *)
val create : unit -> t

(** The base file at [path] with no changes; [None] when it is not one. *)
val map : string -> t option

val find : t -> string -> string option
val set : t -> string -> string -> unit

(** Removes [id] when it maps to [path]. *)
val remove : t -> string -> path:string -> unit

(** Paths under [src] move to [dst], or go when [dst] is [None]. Reads the whole
    base. *)
val move_subtree : t -> src:string -> dst:string option -> unit

(** The changes held in memory. *)
val changes : t -> int

(** The entries of the base file. *)
val base_entries : t -> int

(** Writes every entry, sorted, to a new temporary file in [dir], synced unless
    [sync] is false, and returns its path. *)
val write_temp : ?sync:bool -> t -> dir:string -> string

(** Writes every entry, sorted, to a base file at [path], durably. *)
val write : t -> string -> unit
