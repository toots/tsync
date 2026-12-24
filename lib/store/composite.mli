(** A domain's members presented as one store (spec algorithms/replication.md).

    Writes go to every main synchronously, the first main arbitrating; replicas
    and backfills are filled behind the write by durable, bodyless copy jobs
    that bring each key to the mains' state when they run. Reads go to the
    mains, then readable replicas, then read-only archives, failing over past
    held members and never turning "could not look" into "absent". *)

open Tsync_core

type role = Main | Replica | Backfill | Read_only

val role_of_string : string -> role option
val role_to_string : role -> string

(** Read order: main < replica < archive < backfill. *)
val read_rank : role -> int

type member = { name : string; role : role; store : Store.t }

(** Domain knowledge a copy job needs, injected (06 §1). *)
type knowledge = {
  is_index : Key.t -> bool;  (** per-store caches no copy carries *)
  is_log : Key.t -> bool;
      (** the log, its takeovers, the tree head and the cursor, which a backfill
          does not carry *)
}

(** One copy job, as recorded in its log. *)
type job =
  | Put of Key.t
  | Copy of Key.t * Key.t
  | Delete of Key.t
  | Delete_many of Key.t list
  | Collection_delete of {
      keys : Key.t list;
      run : string;
      shard : string;
      generation : int;
    }
  | Share of string  (** a share's token *)

type record = {
  job : job;
  attempts : int;
  last_error : (string * string) option;
}

val encode_record : record -> string
val decode_record : string -> record option

(** A member name as a directory name: [A-Za-z0-9._-] kept, other bytes [%XX].
*)
val escape_name : string -> string

type t

(** How often the owner checks its pending discard requests, and how the
    bucket-function probe polls and how long it waits. [stall_warning] is the
    copy queues' ({!Dqueue.stalled}). *)
type timing = {
  discard_poll : float;
  probe_poll : float;
  probe_wait : float;
  stall_warning : float;
}

(** 60 s, 5 s, 180 s and {!Dqueue.stall_warning}. *)
val default_timing : timing

(** [data_dir] holds the copies' job logs under
    [deferred-pending/<domain>/<escaped name>/]. A process that is not the
    domain's [owner] submits copy jobs and calls [poke] instead of running them.
*)
val create :
  ?timing:timing ->
  domain:Domain_name.t ->
  data_dir:string ->
  owner:bool ->
  poke:(unit -> unit) ->
  knowledge:knowledge ->
  member list ->
  t

(** The composite: the store every domain layer uses. *)
val store : t -> Store.t

(** The mains alone: where copy jobs read. *)
val source : t -> Store.t

val domain : t -> Domain_name.t

(** Mains, copies, archives. *)
val members : t -> member list

(** The members reads go to: the mains, then the copies that reach. *)
val readable : t -> member list

(** The members readable first, backfills last: the order a reader or a command
    picking one member tries them in. *)
val in_read_order : t -> member list

(** Run the copy logs (owner only). *)
val start : ?paused:bool -> t -> unit

val rescan : t -> unit

(** The copies are owed a key the main holds and whose write this composite
    never saw answered: a claim won with its answer lost. *)
val owe : t -> Key.t -> unit

val rearm : t -> int
val pause : t -> unit
val resume : t -> unit

(** Run the copies' queues to completion within [timeout]; the owner then
    settles the collection generation once. *)
val settle : ?timeout:float -> t -> unit

(** The job a copy log is running: its key, how long it has run, the chunks its
    manifest names and how many are checked, and the bytes sent. *)
type job_progress = {
  job : string;
  file : (string * int) option;  (** a manifest's name and size *)
  elapsed : float;
  chunks : int;
  checked : int;
  sent : int;
}

(** A copy log: jobs owed, the parked among them, jobs completed since the
    process started, and the paths of the records set aside as undecodable, in
    the job log and in the pending discards. *)
type copy_stats = {
  copy : string;
  owed : int;
  parked : int;
  done_ : int;
  set_aside : string list;
  stalled : float option;
  current : job_progress option;
}

val copy_stats : t -> copy_stats list
val parked : t -> (string * string * Dqueue.failure_note) list

(** The write guard (replication §4.9): refuse to write a non-main member while
    a main is offline, as TRANSIENT/LINK naming it. *)
val guard : t -> member -> string -> unit

(** The member share links are made on and its share URL (05 §4.11,
    frontends/http-proxy §A4.6): [name] when given, which must be the main or a
    replica with a share URL; else the first member in read order with one,
    never a backfill. REFUSED saying why. Both a creator and the listener ask
    it, so they agree. *)
val share_member : ?name:string -> t -> member * string

(** [put_share t m ~token body write] writes a file or folder share through
    [write], on the member {!share_member} chose. On a copy that may not hold
    the target yet the body written is pending, and the copy owes the target
    ahead of its backlog (replication §4.3, share jobs); the job clears the
    mark. *)
val put_share : t -> member -> token:string -> string -> (string -> 'a) -> 'a

(** Record, durably, a collection's deletions owed to one copy. *)
val submit_collection_delete :
  t ->
  member ->
  keys:Key.t list ->
  run:string ->
  shard:string ->
  generation:int ->
  unit

(** Collection deletions of this generation not yet settled on any copy, in this
    process's queues or submitted to the owner. *)
val collection_owed : t -> generation:int -> int

(** Whether this machine confirmed the member's bucket function within its
    validity: the member then counts as verified, takes verification requests,
    and as a copy is told its collection deletions by requests (gc §5.7). *)
val function_confirmed : t -> member -> bool

(** Probe a main's or a copy's bucket function now (object-store-common §3),
    saving a confirmation; [false] for a store that declares none. The owner
    probes each one at its start and before a confirmation lapses. *)
val probe : ?cancelled:(unit -> bool) -> t -> member -> bool

(** Queue a check of every chunk of the domain on a member whose bucket function
    is confirmed: one verify request per shard (object-store-common §3). *)
val queue_verification :
  ?cancelled:(unit -> bool) -> t -> member -> [ `Queued of int | `Unsupported ]

(** A discard request present on a copy, with the keys it names and its age. *)
type outstanding = { copy : string; request : Key.t; keys : int; age : float }

val outstanding : t -> outstanding list

(** Rewrite each outstanding request with only the keys the mains still lack,
    deleting one left with none; how many were rewritten or deleted. *)
val retry_outstanding : t -> int
