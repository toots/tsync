(** Share manifests (spec 02 §2.14): the one reading of what a share names, used
    by share servers and by the copy job that brings a share's content. *)

type fields = (string * Yojson.Safe.t) list
type target = [ `File of Key.t | `Dir of Folder_id.t ]

type t = {
  domain : Domain_name.t;
  target : target;
  filename : string;
  site : bool;
  pending : bool;
}

(** The object's fields, when the body is one. *)
val fields : string -> fields option

val domain : fields -> Domain_name.t option

(** What a manifest of this domain shares, or the reason it is refused. *)
val target : Domain_name.t -> fields -> (target, string) result

(** Allowed on a folder share only. *)
val site : target -> fields -> (bool, string) result

val filename : fields -> string
val pending : fields -> bool

(** The expiry, [None] when missing or not a number. *)
val expires : fields -> float option

(** The file or folder share a body holds, when valid. *)
val decode : string -> t option

(** The body with [pending] set or removed. *)
val with_pending : bool -> string -> string

(** Equal but for [pending]. *)
val same : string -> string -> bool
