(** The share server (spec frontends/http-proxy.md §A9, security-model §6):
    public, expiring links to a file or a folder of one domain, served from its
    store and never from any local state. *)

open Tsync_core

type t

(** [logo] is the PNG a link's card shows instead of {!card}. *)
val of_context : ?logo:string -> (module Tsync_remote.Context.S) -> t

(** Whether [token] loads as a valid, live share of this domain (§A9.1). *)
val claims : t -> string -> bool

(** The manifest's domain, when the body parses as one. *)
val manifest_domain : string -> Domain_name.t option

type share = {
  target : [ `File of Key.t | `Dir of Folder_id.t ];
  filename : string;
  site : bool;
}

(** What the manifest body shares, when it parses as a valid one. *)
val manifest_share : string -> share option

(** Whether [token] holds a live share of this domain, a definite absence
    (absent, another domain's or expired), or no answer (§A9.9). *)
val share_state : t -> string -> [ `Live | `Gone | `Unknown ]

(** Deletes [<root>/<token>/] for a valid token; the caller has found its share
    gone on every route. *)
val remove_site : Proxy_options.sites -> string -> unit

val site_dir : Proxy_options.sites -> string -> string

(** [self] is where a thumbnailer reaches this listener's own share links; [tls]
    picks the scheme of the page's absolute URLs when no proxy names one.
    [sites]: a folder share marked [site] is published there and answered by a
    redirect to it (§A9.9). *)
val handle :
  ?self:string ->
  ?sites:Proxy_options.sites ->
  tls:bool ->
  max_zip_members:int ->
  token:string ->
  sub:string ->
  t ->
  Tsync_http.Server.request ->
  (string * string) list ->
  Tsync_http.Server.response

(** The scheme and host a request reached this listener by, as a forwarding
    proxy names them, for a page's absolute URLs. *)
val origin : tls:bool -> Tsync_http.Server.request -> string

(** The generic card image (§A9.8), PNG bytes. *)
val card : string Lazy.t

val html_escape : string -> string

(**/**)

val parse_range :
  int -> string option -> [ `Whole | `Unsatisfiable | `Range of int * int ]

val disposition : string -> string -> string
val media : string -> bool
val fill : string -> (string * string) list -> string
val script_json : Yojson.Safe.t -> string
