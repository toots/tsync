(** Making a setup link from this machine's config (spec
    algorithms/setup-link.md §5.1). [tsync config share] and the owner's
    [setup_link] request both call {!make}; the joining and revoking side reads
    backends through {!proxy_store}. *)

open Tsync_core
open Tsync_config

(** A sentence for the person who asked, and whether it refuses the request
    itself (exit 2) rather than reporting a failure (exit 1). *)
type error = Refused of string | Failed of string

(** A store reached the way a joining machine reaches it. *)
val proxy_store : Domain_name.t -> Setup_link.backend -> Tsync_store.Store.t

(** §6.2: a signed request the server answers only for a domain it serves with
    that secret; raises the driver's failure otherwise. *)
val check_served : Domain_name.t -> Setup_link.backend -> unit

val field : string -> Config.backend -> string option
val trim_slash : string -> string

(** [served d] is the binding secret of a domain this machine serves, which then
    needs [url]; [look d] reads a vault's appearance, called only for a domain
    whose server states extensions. *)
val make :
  served:(Config.domain -> string option) ->
  look:(Config.domain -> Setup_link.vault_look option) ->
  ?url:string ->
  expires:float ->
  Config.t ->
  Config.domain list ->
  (Setup_link.link * Setup_link.stored, error) result
