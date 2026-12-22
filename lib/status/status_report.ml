open Tsync_core
open Tsync_store

let tagged name encode decode =
  ( encode,
    fun j ->
      match decode j with
        | Some v -> Ok v
        | None -> Error (name ^ ": unexpected shape") )

let field k = function `Assoc l -> List.assoc_opt k l | _ -> None
let str k j = match field k j with Some (`String s) -> Some s | _ -> None

let int k j =
  match field k j with
    | Some (`Int i) -> Some i
    | Some (`Float f) -> Some (truncate f)
    | _ -> None

let num k j =
  match field k j with
    | Some (`Int i) -> Some (float_of_int i)
    | Some (`Float f) -> Some f
    | _ -> None

type traffic = {
  up_bytes : int; [@key "upBytes"]
  up_rate : float; [@key "upRate"]
  down_bytes : int; [@key "downBytes"]
  down_rate : float; [@key "downRate"]
}
[@@deriving yojson { strict = false }]

type server = {
  hostname : string;
  pid : int;
  started_at : float; [@key "startedAt"]
  uptime : float; [@key "uptimeSeconds"]
  load_avg : float option; [@key "loadAvg"] [@default None]
  role : string;
  serves : string list;
}
[@@deriving yojson { strict = false }]

type usage = {
  cpu_seconds : float; [@key "cpuSeconds"]
  cpu_percent : float; [@key "cpuPercent"]
  cpu_percent_avg : float; [@key "cpuPercentAvg"]
  rss_bytes : int; [@key "rssBytes"]
  private_bytes : int; [@key "privateBytes"]
  swapped_bytes : int; [@key "swappedBytes"]
  anonymous_bytes : int option; [@key "anonymousBytes"] [@default None]
  file_backed_bytes : int option; [@key "fileBackedBytes"] [@default None]
  heap_bytes : int; [@key "heapBytes"]
  top_heap_bytes : int; [@key "topHeapBytes"]
  stacks_bytes : int option; [@key "stacksBytes"] [@default None]
  minor_collections : int; [@key "minorCollections"]
  major_collections : int; [@key "majorCollections"]
}
[@@deriving yojson { strict = false }]

type level = Log.level = Debug | Info | Warn | Err

let level_to_yojson, level_of_yojson =
  tagged "level"
    (fun l -> `String (Log.name l))
    (function
      | `String s ->
          List.find_opt (fun l -> Log.name l = s) [Debug; Info; Warn; Err]
      | _ -> None)

type listener = {
  port : int option;
  tls : bool;
  in_flight : int; [@key "inFlight"]
  data_in_flight : int; [@key "dataInFlight"]
  shares_in_flight : int; [@key "sharesInFlight"] [@default 0]
  shares_max : int; [@key "sharesMax"] [@default 0]
  bytes_read : int; [@key "bytesRead"]
  bytes_written : int; [@key "bytesWritten"]
  requests : (string * int) list;
}
[@@deriving yojson { strict = false }]

type log_line = { t : float; level : level; message : string }
[@@deriving yojson { strict = false }]

type pool = {
  name : string;
  in_flight : int; [@key "inFlight"]
  waiting : int;
  max : int;
}
[@@deriving yojson { strict = false }]

type self = {
  server : server;
  usage : usage; [@key "process"]
  uplinks : Uplink.link_status list; [@default []]
  traffic : traffic option; [@default None]
  recent_errors : log_line list; [@key "recentErrors"] [@default []]
  pools : pool list; [@default []]
  listener : listener option; [@default None]
}
[@@deriving yojson { strict = false }]

type symlinks = [ `Keep | `Follow | `Skip ]

let symlinks_to_yojson, symlinks_of_yojson =
  let cases = [(`Keep, "keep"); (`Follow, "follow"); (`Skip, "skip")] in
  tagged "symlinks"
    (fun v -> `String (List.assoc v cases))
    (function
      | `String s -> Option.map fst (List.find_opt (fun (_, n) -> n = s) cases)
      | _ -> None)

(* 05 §2.1: where each domain-wide setting in force comes from: "config",
   "main" or "default". *)
type sources = (string * string) list

let sources_to_yojson, sources_of_yojson =
  tagged "domainWide"
    (fun l -> `Assoc (List.map (fun (k, v) -> (k, `String v)) l))
    (function
      | `Assoc l ->
          Some
            (List.filter_map
               (function k, `String v -> Some (k, v) | _ -> None)
               l)
      | _ -> None)

type vault_lock = Vault_lock.t

let vault_lock_to_yojson = Vault_lock.to_json
let vault_lock_of_yojson = Vault_lock.of_json

type settings = {
  versioning : bool;
  symlinks : symlinks;
  chunk_size : int; [@key "chunkSize"]
  chunk_size_default : bool; [@key "chunkSizeDefault"]
  cache_chunk_size : int; [@key "cacheChunkSize"]
  max_uploads : int; [@key "maxUploads"]
  max_chunk_buffers : int; [@key "maxChunkBuffers"]
  max_downloads : int; [@key "maxDownloads"]
  read_only : bool; [@key "readOnly"]
  project_lease : float; [@key "projectLease"] [@default 30.]
  project_quarantine : float; [@key "projectQuarantine"] [@default 300.]
  project_settle : float; [@key "projectSettle"] [@default 600.]
  max_entry_commands : int; [@key "maxEntryCommands"] [@default 256]
  batch_delay : float; [@key "batchDelay"] [@default 10.]
  project_width : int; [@key "projectWidth"] [@default 8]
  projector : string option; [@default None]
  extensions : string list; [@default []]
  vault_lock : vault_lock option; [@key "vaultLock"] [@default None]
  domain_wide : sources; [@key "domainWide"] [@default []]
}
[@@deriving yojson { strict = false }]

type cannot_follow = { entry : int; reason : string }
[@@deriving yojson { strict = false }]

type sync = {
  position : int option; [@default None]
  pending : int;
  in_flight : int option; [@key "inFlight"] [@default None]
  tree_head : int option; [@key "treeHead"] [@default None]
  cannot_follow : cannot_follow option; [@key "cannotFollow"] [@default None]
  failing : string option; [@default None]
}
[@@deriving yojson { strict = false }]

type cache = {
  chunks : int;
  bytes : int;
  pinned_bytes : int; [@key "pinnedBytes"]
  max_cache : int option; [@key "maxCache"] [@default None]
}
[@@deriving yojson { strict = false }]

type queues = {
  pending_files : int; [@key "pendingFiles"]
  parked : int; [@default 0]
  in_flight : string list; [@key "inFlight"]
  bytes_owed : int; [@key "bytesOwed"]
  last_error : string option; [@key "lastError"] [@default None]
  stalled : float option; [@key "stalledSeconds"] [@default None]
}
[@@deriving yojson { strict = false }]

type frontend = {
  kind : string; [@key "type"]
  pid : int option; [@default None]
  mount : string option; [@default None]
  port : int option; [@default None]
  open_handles : int option; [@key "openHandles"] [@default None]
  bytes_read : int option; [@key "bytesRead"] [@default None]
  bytes_written : int option; [@key "bytesWritten"] [@default None]
  shared : bool; [@default false]
  read_only : bool option; [@key "readOnly"] [@default None]
  shares : bool option; [@default None]
  unanswered : bool; [@default false]
  unpresented : int option; [@default None]
  untaken : int option; [@default None]
  pending_folders : int option; [@key "pendingFolders"] [@default None]
}
[@@deriving yojson { strict = false }]

type corrupted =
  | Not_checked of string
  | Checked of { chunks : int; truncated : bool }

let corrupted_to_yojson, corrupted_of_yojson =
  tagged "corrupted"
    (function
      | Not_checked why ->
          `Assoc [("checked", `Bool false); ("reason", `String why)]
      | Checked c ->
          `Assoc
            [
              ("checked", `Bool true);
              ("chunks", `Int c.chunks);
              ("truncated", `Bool c.truncated);
            ])
    (fun j ->
      match field "checked" j with
        | Some (`Bool true) ->
            Some
              (Checked
                 {
                   chunks = Option.value ~default:0 (int "chunks" j);
                   truncated = field "truncated" j = Some (`Bool true);
                 })
        | _ -> Some (Not_checked (Option.value ~default:"" (str "reason" j))))

type reach = Reachable of { latency_ms : float } | Unreachable of string

let reach_to_yojson, reach_of_yojson =
  tagged "reach"
    (function
      | Reachable r ->
          `Assoc [("reachable", `Bool true); ("latencyMs", `Float r.latency_ms)]
      | Unreachable e ->
          `Assoc [("reachable", `Bool false); ("error", `String e)])
    (fun j ->
      match field "reachable" j with
        | Some (`Bool true) ->
            Some
              (Reachable
                 { latency_ms = Option.value ~default:0. (num "latencyMs" j) })
        | _ -> Some (Unreachable (Option.value ~default:"" (str "error" j))))

type disk = {
  free_bytes : int; [@key "freeBytes"]
  total_bytes : int; [@key "totalBytes"]
}
[@@deriving yojson { strict = false }]

type copy_job = {
  job : string;
  path : string option; [@default None]
  size : int option; [@default None]
  chunks : int;
  checked : int;
  sent : int; [@key "sentBytes"]
  elapsed : float; [@key "elapsedSeconds"]
  eta : float option; [@key "etaSeconds"] [@default None]
}
[@@deriving yojson { strict = false }]

type copies = {
  owed : int;
  parked : int;
  set_aside : string list; [@key "setAside"] [@default []]
  rate : float; [@key "jobsPerSec"]
  stalled : float option; [@key "stalledSeconds"] [@default None]
  current : copy_job option; [@default None]
}
[@@deriving yojson { strict = false }]

type config = (string * string) list

let config_to_yojson, config_of_yojson =
  tagged "config"
    (fun l -> `Assoc (List.map (fun (k, v) -> (k, `String v)) l))
    (function
      | `Assoc l ->
          Some
            (List.map
               (fun (k, v) ->
                 ( k,
                   match v with `String s -> s | v -> Yojson.Safe.to_string v ))
               l)
      | _ -> None)

type totals = {
  exact : bool;
  refreshing : bool;
  chunks : int option; [@default None]
  bytes : int option; [@default None]
  manifests : int option; [@default None]
  sampled_ago : float option; [@key "sampledSecondsAgo"] [@default None]
  error : string option; [@default None]
}
[@@deriving yojson { strict = false }]

type backend = {
  name : string;
  kind : string; [@key "type"]
  role : string;
  link : string option; [@default None]
  config : config; [@default []]
  reach : reach;
  corrupted : corrupted;
  health : Health.state;
  disk : disk option; [@default None]
  copies : copies option; [@default None]
  traffic : traffic option; [@default None]
  totals : totals option; [@default None]
}
[@@deriving yojson { strict = false }]

type set_aside = { file : string; path : string }
[@@deriving yojson { strict = false }]

type domain_body = {
  name : string;
  paused : bool;
  main_offline : bool; [@key "mainOffline"] [@default false]
  settings : settings;
  sync : sync;
  set_aside : set_aside list; [@key "setAside"] [@default []]
  cache : cache;
  queues : queues;
  frontends : frontend list; [@default []]
  backends : backend list; [@default []]
}
[@@deriving yojson { strict = false }]

(* 07 §5.5: a domain no process answered for is a stub {name, unanswered}. *)
type domain = Answered of domain_body | Unanswered of string

let domain_to_yojson, domain_of_yojson =
  ( (function
    | Answered b -> domain_body_to_yojson b
    | Unanswered n -> `Assoc [("name", `String n); ("unanswered", `Bool true)]),
    fun j ->
      match (field "unanswered" j, str "name" j) with
        | Some (`Bool true), Some n -> Ok (Unanswered n)
        | _ -> Result.map (fun b -> Answered b) (domain_body_of_yojson j) )

type process = {
  role : string;
  pid : int option; [@default None]
  serves : string list; [@default []]
  error : string option; [@default None]
  self : self option; [@default None]
}
[@@deriving yojson { strict = false }]

type progress = {
  total : int; [@default 0]
  skipped : int; [@default 0]
  finished : int; [@key "done"] [@default 0]
  handled : int; [@default 0]
  remaining : int; [@default 0]
  eta : float option; [@key "etaSeconds"] [@default None]
}
[@@deriving yojson { strict = false }]

type job_state = [ `Running | `Done | `Failed ]

let job_state_to_yojson, job_state_of_yojson =
  let cases = [(`Running, "running"); (`Done, "done"); (`Failed, "failed")] in
  tagged "state"
    (fun v -> `String (List.assoc v cases))
    (function
      | `String s -> Option.map fst (List.find_opt (fun (_, n) -> n = s) cases)
      | _ -> None)

type job = {
  pid : int;
  kind : string;
  domain : string option; [@default None]
  state : job_state;
  error : string option; [@default None]
  progress : progress option; [@default None]
  step : string option; [@default None]
}
[@@deriving yojson { strict = false }]

type warning = {
  level : level;
  message : string;
  count : int;
  first : float;
  last : float;
  pids : int list;
}
[@@deriving yojson { strict = false }]

(* 07 §5.5: grouped by (level, message), newest first. *)
let warnings_of (processes : process list) =
  let selves =
    List.filter_map
      (fun (p : process) ->
        match (p.pid, p.self) with
          | Some pid, Some s -> Some (pid, s)
          | _ -> None)
      processes
  in
  let groups = Hashtbl.create 16 in
  List.iter
    (fun (pid, (s : self)) ->
      List.iter
        (fun (l : log_line) ->
          let key = (l.level, l.message) in
          let w : warning =
            match Hashtbl.find_opt groups key with
              | Some (w : warning) ->
                  {
                    w with
                    count = w.count + 1;
                    first = Float.min w.first l.t;
                    last = Float.max w.last l.t;
                    pids =
                      (if List.mem pid w.pids then w.pids else pid :: w.pids);
                  }
              | None ->
                  {
                    level = l.level;
                    message = l.message;
                    count = 1;
                    first = l.t;
                    last = l.t;
                    pids = [pid];
                  }
          in
          Hashtbl.replace groups key w)
        s.recent_errors)
    selves;
  List.sort
    (fun (a : warning) b -> Float.compare b.last a.last)
    (Hashtbl.fold (fun _ w acc -> w :: acc) groups [])

type presented = { domain : string; frontend : frontend }
[@@deriving yojson { strict = false }]

type answer = {
  domains : domain list; [@default []]
  presented : presented list; [@default []]
  jobs : job list; [@default []]
  self : self;
}
[@@deriving yojson { strict = false }]

let answered answers =
  List.concat_map
    (fun (name, a) ->
      match a with Ok a -> a.domains | Error _ -> [Unanswered name])
    answers

let with_presented domains presented =
  List.map
    (function
      | Answered body ->
          Answered
            {
              body with
              frontends =
                body.frontends
                @ List.filter_map
                    (fun p ->
                      if p.domain = body.name then Some p.frontend else None)
                    presented;
            }
      | Unanswered _ as d -> d)
    domains

type machine = {
  host : string;
  domains : domain list;
  processes : process list;
  uplinks : Uplink.link_status list; [@default []]
  jobs : job list; [@default []]
  warnings : warning list; [@default []]
}
[@@deriving yojson { strict = false }]
