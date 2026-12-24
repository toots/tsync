(** Content and manifests on a domain's store (spec 02 §3–4): chunk upload with
    deduplication, verified downloads, manifests by slot, version history and
    the corruption memo. *)

open Tsync_core
open Tsync_store

(** Where the bytes of chunk [i] come from, decided without I/O: a key reused as
    is, or bytes produced when needed. *)
type source =
  | Stored of Chunk_key.t
  | Bytes of Bigstring.t
  | Lazy of (unit -> Bigstring.t)

(** The bytes offered for a chunk no longer match what the upload started from.
*)
exception Source_changed of string

module Make (_ : Context.S) : sig
  (** The chunk size of new files (01 §3.5): the main's once learned, which is
      binding; INVALID for a domain configured with another. *)
  val chunk_size : unit -> int

  (** The domain-wide settings the main states (05 §2.1), learned in the
      background; [wait] asks the main now while they are unknown. *)
  val stated :
    ?wait:bool ->
    unit ->
    [ `Unknown | `Unstated | `Stated of Store.domain_settings ]

  (** Chunks the main lacks (a "missing chunks" refusal): no longer known until
      put again. The manifest index is dropped for the life of the process. *)
  val drop_memo : Chunk_key.t list -> unit

  (** 02 §4.1, manifest index: the walk naming the chunks the local manifests
      hold, run once presence checks answered "present" have taken [after]
      seconds (30 by default) and every main is gated. Its files go in [dir]. *)
  val index_manifests :
    ?after:float -> dir:string -> ((Chunk_key.t -> unit) -> unit) -> unit

  val put_chunk : Chunk_key.t -> Bigstring.t -> unit

  (** From either space during a collection; CORRUPT when no store holds it. *)
  val get_chunk : Chunk_key.t -> Bigstring.t

  (** Fails unless the body hashes to its key within two reads. *)
  val get_verified_chunk : Chunk_key.t -> Bigstring.t

  val get_chunk_range : Chunk_key.t -> int -> int -> Bigstring.t

  (** Put every chunk the store does not know and build the manifest; nothing is
      published. A marked chunk is re-sent rather than deduplicated. [progress]
      hears every chunk read, [sent] only those put, one call at a time.
      [resendable] (false by default): the caller keeps the bytes until the
      commit, so the manifest index may be trusted. *)
  val upload_chunks :
    ?cancel:bool Atomic.t ->
    ?progress:(int -> unit) ->
    ?sent:(int -> unit) ->
    ?resendable:bool ->
    name:string ->
    size:int ->
    chunk_size:int ->
    times:Fs.times ->
    (int -> source) ->
    Manifest.t

  val get_slot : Folder_id.t -> string -> string option
  val head_slot : Folder_id.t -> string -> Store.entry option

  (** Save the replaced body as a version when versioning: [body] when the
      caller read the slot, else what the slot holds. Fails as the put does. *)
  val save_version : ?body:Bigstring.t -> Key.t -> unit

  (** Put a manifest, saving a version first unless [save] is false. A
      projection is its only caller. *)
  val put_manifest : ?save:bool -> Key.t -> Manifest.t -> unit

  (** Versions of a slot, newest first, with their timestamps in ns. *)
  val list_versions : Folder_id.t -> string -> (int64 * Store.entry) list

  (** Every version group ([<folder id>/<leaf hash>]), or those of one folder,
      with its versions, newest first: one listing of the version area. *)
  val all_versions :
    ?folder:Folder_id.t -> unit -> (string * (int64 * Store.entry) list) list

  val get_version : Store.entry -> string
end
