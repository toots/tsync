(** 01 §2.8: the kinds of filesystem whose spelling of a name stands for the
    name's record. *)

type t =
  | Exact  (** conflates no two names *)
  | Preserving  (** returns the spelling it stores for an entry *)
  | Unknown

val to_string : t -> string
val of_string : string -> t option

(** The kind a filesystem type claims, which [detect] confirms. *)
val of_type : string -> t

(** The kind of the filesystem holding [root], by its type, confirmed by a probe
    in a temporary directory of [root], which it creates. *)
val detect : string -> t
