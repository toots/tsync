(** Stored keys and prefixes (spec 01 §2.1, 02 §2.3).

    A key is built only by the namers below or by {!of_string}, the validating
    boundary for names that come from outside (a listing, a peer, a job record);
    no free string reaches a store. *)

type t = private string
type prefix = private string

(** The key grammar of 01 §2.1, else [None]. *)
val of_string : string -> t option

(** Raises INVALID. *)
val v : ?op:string -> string -> t

val prefix_of_string : string -> prefix option
val prefix : ?op:string -> string -> prefix
val to_string : t -> string
val prefix_to_string : prefix -> string

(** [k ^ "/"]. *)
val as_prefix : t -> prefix

val under : prefix -> t -> bool

(** The part of a key after a prefix it lies under. *)
val rel : prefix -> t -> string

val equal : t -> t -> bool
val compare : t -> t -> int

(** {1 Namers} *)

val root : prefix
val domain_prefix : Domain_name.t -> prefix
val manifests : Domain_name.t -> prefix

(** The surviving chunk space. *)
val chunks : Domain_name.t -> prefix

(** The outgoing space of an open collection. *)
val chunks_from : Domain_name.t -> prefix

val versions : Domain_name.t -> prefix
val cursor : Domain_name.t -> t
val log : Domain_name.t -> prefix

(** An entry number as written: 16 decimal digits (03 §2.4). *)
val entry_number : int -> string

val log_entry : Domain_name.t -> int -> t
val tree_head : Domain_name.t -> t
val takeovers : Domain_name.t -> prefix
val takeover : Domain_name.t -> int -> generation:int -> t
val void : Domain_name.t -> int -> t
val gc_run : Domain_name.t -> t
val gc_expiry : Domain_name.t -> t
val gc_generation : Domain_name.t -> t

(** The collection's run lock file on a filesystem store; not a store object. *)
val gc_lock : Domain_name.t -> t

(** The collection's publish lock file on a filesystem store; not a store
    object. *)
val gc_publish_lock : Domain_name.t -> t

val corrupted : Domain_name.t -> prefix
val verify_jobs : Domain_name.t -> prefix
val gc_jobs : Domain_name.t -> prefix

(** [tsync/<d>/share-logo], the image the cards of [d]'s links show when a share
    function serves them (http-proxy §A4.6). *)
val share_logo : Domain_name.t -> t

val shares : prefix
val share_cache : prefix

(** [tsync/shares/<token>] for a token a reader accepts: 1 to 128 lowercase hex
    characters (security §6.1). Anything else in the share space is a cached
    artifact, never a manifest. *)
val share : string -> t option

(** [tsync/shares/cache/<d>/]: the share cache of domain [d]'s links, a root of
    [d] like its own tree, so a listener confines it to [d]'s route (security
    §6.4). *)
val share_cache_of : Domain_name.t -> prefix

(** [tsync/shares/cache/<d>/<token>.data], the download of a share: a file's
    bytes or a folder's zip. *)
val share_download : Domain_name.t -> string -> t option

(** [tsync/shares/cache/<d>/<token>.jpg], the share's preview image (02 §2.14).
*)
val share_preview : Domain_name.t -> string -> t option

(** [tsync/shares/cache/<d>/<token>.site], the record of a site share published
    whole (02 §2.14). *)
val share_site : Domain_name.t -> string -> t option

(** [tsync/shares/cache/<d>/<token>.build], the record of a folder archive a
    share function is building; its build objects are
    [<token>.build.<build id>.<name>] beside it (02 §2.14). *)
val share_build : Domain_name.t -> string -> t option

(** [tsync/shares/cache/<d>/<token>/], where a folder share's files are cached
    as they are fetched. *)
val share_files : Domain_name.t -> string -> prefix option

(** Every artifact keyed by [token]: its download, preview image, site record
    and build record, which go with the share; its files are under
    {!share_files}, and its build objects are named by build id. *)
val share_artifacts : Domain_name.t -> string -> t list

(** The domain whose share cache holds a key or name; [cache/compose-tmp/] is
    scratch of the layout before caches had a domain, and names none. *)
val share_cache_domain : string -> Domain_name.t option

(** What a key or name of [d]'s share cache is, with the token it belongs to;
    [None] for anything else, such as assembly scratch. *)
val cache_artifact :
  Domain_name.t ->
  string ->
  ([ `Download | `Preview | `Site | `Build | `Build_object | `File ] * string)
  option

val shard_prefix : Domain_name.t -> string -> prefix
val chunk : Domain_name.t -> Chunk_key.t -> t
val chunk_from : Domain_name.t -> Chunk_key.t -> t
val namespace : Domain_name.t -> Folder_id.t -> prefix

(** A folder's child slot: the namespace and the dual hash of the leaf. *)
val child : Domain_name.t -> Folder_id.t -> string -> t

val anchor : Domain_name.t -> Folder_id.t -> t
val index : Domain_name.t -> Folder_id.t -> t

(** [versions/<group>/<ns>], the group being [<folder id>/<leaf hash>]. *)
val version : Domain_name.t -> group:string -> ns:int64 -> t

val verify_job : Domain_name.t -> string -> t
val discard_job : Domain_name.t -> run:string -> shard:string -> t

(** The corruption marker of a chunk. *)
val marker : Domain_name.t -> Chunk_key.t -> t

(** The four roots a domain owns on a listener. *)
val roots : Domain_name.t -> prefix list

(** {1 Readers} *)

val split_last : string -> string * string
val leaf : t -> string

(** The segment before the leaf: a child key's folder id. *)
val parent_segment : t -> string

(** The chunk a surviving-space key names. *)
val chunk_of : t -> Chunk_key.t option

(** The marker key of a surviving-space chunk key, of any domain. *)
val marker_of : t -> t option

(** A surviving-space chunk key of any domain, split. *)
val chunk_parts : t -> (Domain_name.t * Chunk_key.t) option

(** A version key of any domain, split: its history group is the folder id and
    the dual digest of the name (data-model/backend §2.9). *)
type version_parts = { folder : string; digest : string; ns : int64 }

val version_parts : t -> version_parts option

(** An outgoing-space chunk key of any domain, split. *)
val outgoing_chunk : t -> (Domain_name.t * Chunk_key.t) option

(** Any key inside an outgoing space, chunk or not. *)
val is_outgoing : t -> bool

(** The outgoing-space prefix matching a prefix inside a surviving space. *)
val outgoing_prefix : prefix -> prefix option

(** The domain of a key in the log, a manifest area or a version area. *)
val domain_of_reference : t -> Domain_name.t option

val is_log_entry : t -> bool
val chunk_of_marker : t -> (Domain_name.t * Chunk_key.t) option
val parse_verify_job : t -> (Domain_name.t * string) option

(** Domain, run and shard. *)
val parse_discard_job : t -> (Domain_name.t * string * string) option

(** Leaves a store keeps for itself begin with [.tsync-]. *)
val is_internal_leaf : string -> bool

(** Directly under [namespace], with a leaf that is not internal. *)
val is_child_of : namespace:prefix -> t -> bool

(** The folder id whose namespace holds a key of the manifest area. *)
val folder_of_namespace_key : Domain_name.t -> t -> Folder_id.t option

(** A collection's run name: [started * 1000] rounded, 13 digits. *)
val run_name : float -> string

(** A fresh reserved run name for one bucket-function probe (02 §2.13): [0] and
    twelve random hex digits, which no collection's run name is. *)
val probe_run : unit -> string

val is_probe_run : string -> bool
