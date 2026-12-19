type t = string
type prefix = string

let of_string s = if Names.valid_key s then Some s else None

let v ?(op = "") s =
  if Names.valid_key s then s else Fail.invalid ~op "invalid key %S" s

let prefix_of_string s = if Names.valid_prefix s then Some s else None

let prefix ?(op = "") s =
  if Names.valid_prefix s then s else Fail.invalid ~op "invalid prefix %S" s

let to_string k = k
let prefix_to_string p = p
let as_prefix k = k ^ "/"
let under p k = String.starts_with ~prefix:p k
let equal = String.equal
let compare = String.compare

let rel p k =
  if under p k then
    String.sub k (String.length p) (String.length k - String.length p)
  else invalid_arg "Key.rel"

let root = "tsync/"
let domain_prefix d = "tsync/" ^ Domain_name.to_string d ^ "/"
let manifests d = domain_prefix d ^ "manifests/"
let chunks d = domain_prefix d ^ "chunks/"
let chunks_from d = domain_prefix d ^ "chunks.from/"
let versions d = domain_prefix d ^ "versions/"
let cursor d = domain_prefix d ^ "cursor"
let log d = domain_prefix d ^ "log/"
let entry_number n = Printf.sprintf "%016d" n

let log_entry d n =
  Printf.sprintf "%s%012d/%s" (log d) (n / 10_000) (entry_number n)

let tree_head d = domain_prefix d ^ "tree-head"
let takeovers d = domain_prefix d ^ "log-takeover/"

let takeover d n ~generation =
  Printf.sprintf "%s%d-%d" (takeovers d) n generation

let void d n = Printf.sprintf "%s%d-void" (takeovers d) n
let gc_run d = domain_prefix d ^ "gc-run"
let gc_expiry d = domain_prefix d ^ "gc-expiry"
let gc_generation d = domain_prefix d ^ "gc-generation"
let gc_lock d = domain_prefix d ^ "gc-run.lock"
let gc_publish_lock d = domain_prefix d ^ "gc-publish.lock"
let corrupted d = "tsync/corrupted/" ^ Domain_name.to_string d ^ "/"
let verify_jobs d = "tsync/verify-jobs/" ^ Domain_name.to_string d ^ "/"
let gc_jobs d = "tsync/gc-jobs/" ^ Domain_name.to_string d ^ "/"
let share_logo d = domain_prefix d ^ "share-logo"
let shares = "tsync/shares/"
let share_cache = "tsync/shares/cache/"

let share token =
  let n = String.length token in
  if n >= 1 && n <= 128 && String.for_all Names.is_hexlower token then
    Some (shares ^ token)
  else None

let share_cache_of d = share_cache ^ Domain_name.to_string d ^ "/"

let token_key d token suffix =
  Option.map (fun _ -> share_cache_of d ^ token ^ suffix) (share token)

let share_download d token = token_key d token ".data"
let share_preview d token = token_key d token ".jpg"
let share_site d token = token_key d token ".site"
let share_build d token = token_key d token ".build"
let share_files d token = token_key d token "/"

let share_artifacts d token =
  List.filter_map
    (fun key -> key d token)
    [share_download; share_preview; share_site; share_build]

let share_cache_domain k =
  if under share_cache k then (
    let start = String.length share_cache in
    match String.index_from_opt k start '/' with
      | Some stop -> (
          match String.sub k start (stop - start) with
            | "compose-tmp" -> None
            | segment -> Result.to_option (Domain_name.of_string segment))
      | None -> None)
  else None

let token_of name = Option.map (fun _ -> name) (share name)

let cache_artifact d k =
  if under (share_cache_of d) k then (
    let rel = rel (share_cache_of d) k in
    match String.index_opt rel '/' with
      | Some stop ->
          Option.map (fun t -> (`File, t)) (token_of (String.sub rel 0 stop))
      | None ->
          (* A token is hex, so its artifact's kind is all after the first dot. *)
          Option.bind (String.index_opt rel '.') (fun dot ->
              let kind =
                match String.sub rel dot (String.length rel - dot) with
                  | ".data" -> Some `Download
                  | ".jpg" -> Some `Preview
                  | ".site" -> Some `Site
                  | ".build" -> Some `Build
                  | ext when String.starts_with ~prefix:".build." ext ->
                      Some `Build_object
                  | _ -> None
              in
              Option.bind kind (fun kind ->
                  Option.map
                    (fun t -> (kind, t))
                    (token_of (String.sub rel 0 dot)))))
  else None

let shard_prefix d sss = chunks d ^ sss ^ "/"
let chunk d k = chunks d ^ Chunk_key.shard k ^ "/" ^ Chunk_key.to_string k

let chunk_from d k =
  chunks_from d ^ Chunk_key.shard k ^ "/" ^ Chunk_key.to_string k

let namespace d id = manifests d ^ Folder_id.to_string id ^ "/"
let child d id leaf = namespace d id ^ Xxh.dual leaf
let anchor d id = namespace d id ^ ".tsync-parent"
let index d id = namespace d id ^ ".tsync-index"
let version d ~group ~ns = versions d ^ group ^ "/" ^ Printf.sprintf "%Ld" ns
let verify_job d sss = verify_jobs d ^ sss
let discard_job d ~run ~shard = gc_jobs d ^ run ^ "/" ^ shard
let marker d k = corrupted d ^ Chunk_key.shard k ^ "/" ^ Chunk_key.to_string k
let roots d = [domain_prefix d; corrupted d; verify_jobs d; gc_jobs d]

let split_last s =
  match String.rindex_opt s '/' with
    | None -> ("", s)
    | Some i ->
        (String.sub s 0 i, String.sub s (i + 1) (String.length s - i - 1))

let leaf k = snd (split_last k)
let parent_segment k = leaf (fst (split_last k))

(* Domain names hold no '/', so the second segment is always the domain. *)
let area k =
  match String.split_on_char '/' k with
    | "tsync" :: d :: area :: rest -> (
        match Domain_name.of_string d with
          | Ok d -> Some (d, area, rest)
          | Error _ -> None)
    | _ -> None

let chunk_in space k =
  match area k with
    | Some (d, a, [sss; leaf]) when a = space -> (
        match Chunk_key.of_string leaf with
          | Some c when Chunk_key.shard c = sss -> Some (d, c)
          | _ -> None)
    | _ -> None

let chunk_parts k = chunk_in "chunks" k

type version_parts = { folder : string; digest : string; ns : int64 }

let version_parts k =
  match area k with
    | Some (_, "versions", [folder; digest; ns]) ->
        Option.map (fun ns -> { folder; digest; ns }) (Int64.of_string_opt ns)
    | _ -> None

let chunk_of k = Option.map snd (chunk_parts k)
let outgoing_chunk k = chunk_in "chunks.from" k

let is_outgoing k =
  match area k with Some (_, "chunks.from", _) -> true | _ -> false

(* The sentinel makes the prefix end inside the space, even at its root. *)
let outgoing_prefix p =
  match area (p ^ "x") with
    | Some (d, "chunks", rest) ->
        let rest = String.concat "/" rest in
        Some (chunks_from d ^ String.sub rest 0 (String.length rest - 1))
    | _ -> None

let domain_of_reference k =
  match area k with
    | Some (d, ("manifests" | "versions" | "log"), _) -> Some d
    | _ -> None

let is_log_entry k = match area k with Some (_, "log", _) -> true | _ -> false
let marker_of k = Option.map (fun (d, c) -> marker d c) (chunk_parts k)

let chunk_of_marker k =
  match String.split_on_char '/' k with
    | ["tsync"; "corrupted"; d; sss; leaf] -> (
        match (Domain_name.of_string d, Chunk_key.of_string leaf) with
          | Ok d, Some c when Chunk_key.shard c = sss -> Some (d, c)
          | _ -> None)
    | _ -> None

let after p k =
  if String.starts_with ~prefix:p k then
    Some (String.sub k (String.length p) (String.length k - String.length p))
  else None

let parse_verify_job k =
  match after "tsync/verify-jobs/" k with
    | None -> None
    | Some rest -> (
        let d, sss = split_last rest in
        match Domain_name.of_string d with
          | Ok d when Names.valid_shard sss -> Some (d, sss)
          | _ -> None)

let parse_discard_job k =
  match after "tsync/gc-jobs/" k with
    | None -> None
    | Some rest -> (
        let rest', shard = split_last rest in
        let d, run = split_last rest' in
        match Domain_name.of_string d with
          | Ok d when run <> "" && Names.valid_shard shard ->
              Some (d, run, shard)
          | _ -> None)

let is_internal_leaf = Names.has_sentinel

let is_child_of ~namespace k =
  match after namespace k with
    | Some rest ->
        rest <> ""
        && (not (String.contains rest '/'))
        && not (is_internal_leaf rest)
    | None -> false

let folder_of_namespace_key d k =
  match after (manifests d) k with
    | Some rest -> (
        match String.index_opt rest '/' with
          | Some i -> Folder_id.of_string (String.sub rest 0 i)
          | None -> None)
    | None -> None

let run_name started = Printf.sprintf "%013.0f" (Float.round (started *. 1000.))

(* A leading zero is older than any collection's run name. *)
let probe_run () = "0" ^ String.sub (Ids.token ()) 0 12
let is_probe_run run = String.length run = 13 && run.[0] = '0'
