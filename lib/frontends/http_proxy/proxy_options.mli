(** The http-proxy options of every domain that lists the frontend (spec
    frontends/http-proxy.md §A3): one listener shared by all, and per-domain
    settings that inherit a value every binding agrees on. A violation raises
    {!Tsync_config.Config.Invalid} naming the option. *)

open Tsync_config

(** Where site shares are published, and the base URL, without a trailing [/],
    the operator's static file server serves that directory at (§A9.9). *)
type sites = { root : string; url : string }

type listener = {
  port : int;
  binds : string list;  (** addresses; loopback only without TLS unless named *)
  tls : (string * string) option;  (** certificate and key *)
  max_concurrent : int option;
  max_put_body : int;
  max_bulk_body : int;
  max_body_memory : int;
  max_share_responses : int;
  max_zip_members : int;
  sites : sites option;
  push : Push.options option;  (** the four [push_*] options (§A4.7) *)
  limits : Tsync_http.Server.limits;
}

(** [shares]: [`Self] serves [/s/]; [`Member m] hands out the share links of the
    domain's member [m], checked against the domain when routes are built
    (§A4.6). [share_logo]: the path of the image its links' cards show, only on
    a domain whose links this listener or a store's share function serves. *)
type binding = {
  domain : Config.domain;
  secret : string;
  shares : [ `Off | `Self | `Member of string ];
  share_logo : string option;
  read_only : bool;
  uploads : bool;  (** §A4.8 *)
  project_commits : bool;
  max_entry_commands : int option;
}

(** Whether the domain's member of that name is another tsync server, which
    answers its links with its own logo (§A4.6). *)
val is_peer : Config.domain -> string -> bool

(** [None] when no domain lists the frontend. *)
val resolve : Config.t -> (listener * binding list) option
