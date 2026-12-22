(** The store contract (spec 06 §3). A store is a record of operations; every
    driver and the composite of a domain's members produce one, so callers never
    learn which they face.

    Every operation fails with exactly one kind of {!Tsync_core.Fail}; "could
    not look" is never "absent". *)

open Tsync_core

type entry = {
  key : Key.t;
  size : int;
  last_modified : float;
      (** wall-clock epoch seconds, finest resolution kept *)
  etag : string option;  (** the store's version name, when it has one *)
  checksum : Checksum.t option;
      (** the checksum the store's service keeps for the body, never one
          computed to fill the field (06 §2.2) *)
}

(** The domain-wide settings in force on a main that states them (05 §2.1). *)
type domain_settings = {
  chunk : int;
  symlinks : [ `Keep | `Follow | `Skip ];
  lease : float;
  quarantine : float;
  settle : float;
  entry_commands : int;
  projector : string option;
  extensions : string list;  (** 05 §2.1 rule 5: the domain's, stated *)
  vault_lock : Vault_lock.t;  (** rule 7: the domain's, stated *)
}

val policies : (string * [ `Keep | `Follow | `Skip ]) list
val domain_settings_to_json : domain_settings -> Yojson.Safe.t

(** [None] unless every field is well-formed. *)
val domain_settings_of_json : Yojson.Safe.t -> domain_settings option

type caps = {
  share_url : string option;
  chunk_size : int option;  (** recommended for new files *)
  max_concurrency : int option;
  verified : bool;
      (** every chunk this store takes is checked, by someone known to run *)
  gated : bool;
      (** a write naming a chunk the store lacks is refused (gc.md §5.4) *)
  domain_settings : domain_settings option;
  read_only : bool;  (** every write of this domain is refused *)
}

(** The answer to a conditional create: [Won] when the name holds exactly the
    body asked for, [Held b] when another writer's [b] holds it. *)
type claim = Won | Held of Bigstring.t

(** Upload admission (06 §6): [Wait] acquires, [Best_effort] fails CANCELLED
    rather than wait. *)
type mode = Wait | Best_effort

(** The answer to a conditional replace (06 §3.11): [Changed] when the key no
    longer held the object the caller read, and nothing was written. *)
type replaced = Written | Changed

(** Where [compute_checksum] reads the bytes, cheapest first (06 §3.12). *)
type locality = Local | Proxy | Remote

(** One folder of a [list_many] answer: its whole listing and a body (or
    absence) for each child object. *)
type folder = {
  prefix : Key.prefix;
  listing : entry list;
  bodies : (Key.t * Bigstring.t option) list;
}

type traffic = { uploaded : int Atomic.t; downloaded : int Atomic.t }

(** A far end's receipt of a probe (06 §3.2): [epoch] names the origin of its
    clock, [at] reads that clock as the request arrived, and [sent] reads
    {!Tsync_core.Rt.now} as the request was written, all in seconds. *)
type stamp = { epoch : string; at : float; sent : float }

type t = {
  name : string;  (** for messages: the member's name *)
  put : ?mode:mode -> Key.t -> Bigstring.t -> unit;
  put_if_absent : Key.t -> Bigstring.t -> claim;
  put_if_unchanged : Key.t -> Bigstring.t -> entry option -> replaced;
      (** write only if the key still holds the object of that entry's etag, or
          no object for [None]; REFUSED when that cannot be evaluated *)
  get_opt : Key.t -> Bigstring.t option;
  get_range : Key.t -> int -> int -> Bigstring.t option;
      (** [offset], [length]: the bytes up to the end, empty past it, [None]
          when absent. *)
  head_opt : Key.t -> entry option;
  probe : (Key.t -> stamp option) option;
      (** declared where the far end stamps its receipt; without it the probe is
          a [head_opt] *)
  compute_checksum : Key.t -> string -> Checksum.t option;
      (** the body's checksum under an algorithm of {!Checksum}, computed where
          the bytes are; [None] when absent *)
  delete : Key.t -> bool;  (** whether an object was removed *)
  delete_multi : Key.t list -> unit;
      (** absent keys succeed; any other refusal fails the whole call *)
  copy : Key.t -> Key.t -> unit;
  list_prefix : ?max_keys:int -> Key.prefix -> entry list;
      (** every valid key under the prefix, recursively, in ascending order *)
  watch : Key.t -> string option -> unit;
      (** return when the key may have changed, or after at most
          {!watch_interval}; the argument is the token last seen *)
  get_many : (Key.t list -> Bigstring.t option list) option;
  list_many : (Key.prefix list -> folder list) option;
  push_register : (string -> bool) option;
      (** http-proxy wire §5.6: sends a registration's JSON body; [false] when
          the server does not push. [None] for a store that is no tsync server.
      *)
  bucket_functions : bool;
      (** requests put under [tsync/gc-jobs/] and [tsync/verify-jobs/] may be
          consumed by a bucket-side function; whether one is deployed is the
          owner's confirmation (06 §3.8) *)
  capabilities : Key.prefix -> caps;
  fast_read : unit -> bool;
      (** whether a whole chunk costs about what a range does, asked at each
          read: a composite answers for the member that reads now *)
  locality : locality;
  local_path : string option;
  health : Tsync_core.Health.t;
  traffic : traffic option;
}

val no_caps : caps
val new_traffic : unit -> traffic

(** [get_opt], turning a clean absence into ABSENT. *)
val get : t -> Key.t -> Bigstring.t

val watch_interval : float

(** The watch token of a body: surrounding whitespace removed. *)
val token : Bigstring.t option -> string option

(** Refuse a malformed range before any request, and send nothing for an empty
    bulk list. Every driver is wrapped in it. *)
val checked : t -> t

(** The validating boundary for a name a store listed: [None], with a warning
    once, for a name that is not a valid key. *)
val listed : string -> string -> Key.t option

val max_batch_keys : int
val max_batch_bytes : int
val max_batch_folders : int

(** Read many listed entries: native batches within the key and byte caps where
    declared, else one read each, eight at a time. A batch failing permanently
    is re-asked key by key. *)
val read_many : t -> entry list -> (Key.t * Bigstring.t option) list

(** How many keys a store with no batch read is read at once. *)
val single_read_width : int

(** {!read_many} of keys no listing gave, batched by the key cap alone. *)
val read_keys : t -> Key.t list -> (Key.t * Bigstring.t option) list

val count_down : t -> int -> unit
