(** A domain's own image for its share links' cards (spec
    frontends/http-proxy.md §A9.8), from its [shareLogo] option.

    The store server reads it with {!load} before it listens. It then answers
    with it, or, when a member serves the links, keeps that member's copy equal
    to it with {!keep_copy}. *)

open Tsync_core
open Tsync_store

val max_bytes : int

(** Whether the bytes are a PNG of at most {!max_bytes}. *)
val valid : string -> bool

(** The bytes of the file at a path. Raises {!Tsync_config.Config.Invalid}
    naming the domain and the option. *)
val load : domain:Domain_name.t -> string -> string

(** Makes the store hold the logo, or none for [None], writing only on a
    difference. *)
val settle : Store.t -> Domain_name.t -> string option -> unit

(** {!settle}, tried again every [retry] seconds (60) until it succeeds or the
    process stops. *)
val keep_copy :
  ?retry:float -> Store.t -> Domain_name.t -> string option -> unit
