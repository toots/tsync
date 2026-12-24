open Status_report
module Uplink = Tsync_store.Uplink

let isize = Tsync_core.Narrate.size
let rate = Tsync_core.Narrate.rate
let duration = Tsync_core.Narrate.duration

(* The first folder and as many trailing parts as fit in [width]. *)
let shorten ?(width = 60) path =
  if String.length path <= width then path
  else (
    match String.split_on_char '/' path with
      | first :: (_ :: _ as rest) ->
          let rec keep acc len = function
            | part :: more when len + String.length part + 1 <= width ->
                keep (part :: acc) (len + String.length part + 1) more
            | _ -> acc
          in
          let tail =
            match keep [] (String.length first + 2) (List.rev rest) with
              | [] -> [List.nth rest (List.length rest - 1)]
              | tail -> tail
          in
          String.concat "/" (first :: "…" :: tail)
      | _ -> path)

let plural n one many = Printf.sprintf "%d %s" n (if n = 1 then one else many)

let row b indent label value =
  Printf.bprintf b "%s%-16s %s\n" indent label value

let some_list l = List.filter_map Fun.id l

let settings b (s : settings) =
  row b "  " "settings"
    (String.concat ", "
       [
         ("versioning " ^ if s.versioning then "on" else "off");
         ("symlinks "
         ^
           match s.symlinks with
           | `Keep -> "keep"
           | `Follow -> "follow"
           | `Skip -> "skip");
         ("chunk " ^ isize s.chunk_size
         ^ if s.chunk_size_default then " (default)" else "");
         "cache chunk " ^ isize s.cache_chunk_size;
       ]);
  (* 05 §2.1: the advanced settings that are not the application's default. *)
  let advanced =
    let seconds = Printf.sprintf "%g s" in
    let wide name key value =
      match List.assoc_opt key s.domain_wide with
        | Some "main" ->
            Some (Printf.sprintf "%s %s (from the main)" name value)
        | Some "config" -> Some (Printf.sprintf "%s %s" name value)
        | _ -> None
    and own name value default =
      if value = default then None else Some (name ^ " " ^ value)
    in
    List.filter_map Fun.id
      [
        wide "lease" "projectLease" (seconds s.project_lease);
        wide "quarantine" "projectQuarantine" (seconds s.project_quarantine);
        wide "settle" "projectSettle" (seconds s.project_settle);
        wide "entry" "maxEntryCommands" (string_of_int s.max_entry_commands);
        own "batch delay" (seconds s.batch_delay) (seconds 10.);
        own "projection width" (string_of_int s.project_width) "8";
      ]
  in
  if advanced <> [] then row b "  " "advanced" (String.concat ", " advanced);
  (* 07 §5.5: the extensions in force, and where they come from. *)
  row b "  " "extensions"
    ((if s.extensions = [] then "none" else String.concat ", " s.extensions)
    ^
    if List.assoc_opt "extensions" s.domain_wide = Some "main" then
      " (from the main)"
    else "");
  (* vault §6.2: the auto-lock in force, when there is one. *)
  Option.iter
    (fun (v : Tsync_core.Vault_lock.t) ->
      row b "  " "vault lock"
        (String.concat ", "
           (List.filter_map Fun.id
              [
                Option.map (Printf.sprintf "%d min idle") v.idle_minutes;
                (if v.on_screen_lock then Some "screen lock" else None);
                Option.map (Printf.sprintf "%d h after unlock") v.max_hours;
              ])
        ^
        if List.assoc_opt "vaultLock" s.domain_wide = Some "main" then
          " (from the main)"
        else ""))
    s.vault_lock;
  (* publication §4.6: who projects the entries this machine commits. *)
  row b "  " "projection"
    (match s.projector with
      | Some p ->
          Printf.sprintf "by the main's server (%s)"
            (String.sub p 0 (min 8 (String.length p)))
      | None -> "by this machine");
  row b "  " "concurrency"
    (Printf.sprintf "%s, %s, %s"
       (plural s.max_uploads "upload" "uploads")
       (plural s.max_chunk_buffers "chunk buffer" "chunk buffers")
       (plural s.max_downloads "download" "downloads"));
  if s.read_only then row b "  " "read-only" "yes"

let cache b (c : cache) =
  row b "  " "cache"
    (String.concat ", "
       (some_list
          [
            Some (plural c.chunks "chunk" "chunks");
            Some
              (isize c.bytes
              ^ Option.fold ~none:""
                  ~some:(fun m -> " of " ^ isize m)
                  c.max_cache);
            (if c.pinned_bytes > 0 then Some (isize c.pinned_bytes ^ " pinned")
             else None);
          ]))

let sync b (d : domain_body) =
  let s = d.sync in
  if d.paused then row b "  " "PAUSED" "changes stay local until resumed";
  if d.main_offline then
    row b "  " "MAIN OFFLINE" "reads and publishing wait for it";
  if s.pending > 0 then
    row b "  " "pending"
      (plural s.pending "change" "changes"
      ^ " to commit"
      ^
        match s.in_flight with
        | Some n -> Printf.sprintf ", creating entry %d" n
        | None -> "");
  (match (s.position, s.tree_head) with
    | Some position, Some tree when tree < position ->
        row b "  " "projecting"
          (Printf.sprintf "the store's tree is at entry %d of %d" tree position)
    | _ -> ());
  Option.iter
    (fun (c : cannot_follow) ->
      row b "  " "CANNOT FOLLOW"
        (Printf.sprintf "log entry %d: %s; nothing is fetched or pushed" c.entry
           c.reason))
    s.cannot_follow;
  Option.iter
    (fun reason ->
      row b "  " "SYNC FAILING" (reason ^ "; retried until it runs"))
    s.failing;
  List.iter
    (fun (e : set_aside) ->
      row b "  " "UNREADABLE EDIT"
        (Printf.sprintf
           "%s: its unpublished changes cannot be read; what remains is at %s, \
            and deleting that file ends this warning"
           e.file e.path))
    d.set_aside

let stalled b indent what =
  Option.iter (fun quiet ->
      row b indent "STALLED"
        (Printf.sprintf "%s: nothing moved for %s" what (duration quiet)))

let queues b (q : queues) =
  if q.pending_files > 0 then
    row b "  " "uploads"
      (plural q.pending_files "file" "files"
      ^ " pending, " ^ isize q.bytes_owed ^ " owed"
      ^
        match q.in_flight with
        | [] -> ""
        | l -> ", sending " ^ String.concat ", " l);
  stalled b "  " "uploads" q.stalled;
  if q.parked > 0 then
    row b "  " "PARKED"
      (plural q.parked "upload" "uploads"
      ^ Option.fold ~none:"" ~some:(fun e -> ": " ^ e) q.last_error)

let traffic b indent (t : traffic) =
  row b indent "traffic"
    (Printf.sprintf "up %s (%s), down %s (%s)" (isize t.up_bytes)
       (rate t.up_rate) (isize t.down_bytes) (rate t.down_rate))

let frontend b (f : frontend) =
  Printf.bprintf b "  Frontend %-10s %s%s\n" f.kind
    (String.concat "  "
       (some_list
          [
            Option.map (Printf.sprintf "pid %d") f.pid;
            f.mount;
            Option.map (Printf.sprintf "port %d") f.port;
            (if f.shared then Some "shared" else None);
            (if f.read_only = Some true then Some "read-only" else None);
            (if f.shares = Some true then Some "share links" else None);
          ]))
    (if f.unanswered then "  NOT ANSWERING" else "");
  (match f.open_handles with
    | Some n when n > 0 -> row b "    " "open" (plural n "handle" "handles")
    | _ -> ());
  List.iter
    (fun (label, count) ->
      match count with
        | Some n when n > 0 -> row b "    " label (string_of_int n)
        | _ -> ())
    [
      ("not shown", f.unpresented);
      ("not taken", f.untaken);
      ("folders pending", f.pending_folders);
    ];
  match (f.bytes_read, f.bytes_written) with
    | Some r, Some w when r > 0 || w > 0 ->
        row b "    " "io"
          (Printf.sprintf "read %s, written %s" (isize r) (isize w))
    | _ -> ()

let totals (t : totals) =
  let failed =
    Option.fold ~none:""
      ~some:(fun e -> "; the last count failed: " ^ e)
      t.error
  in
  match (t.chunks, t.bytes, t.manifests, t.sampled_ago) with
    | Some chunks, Some bytes, Some manifests, Some ago ->
        Printf.sprintf "%s%s (%s), %s; counted %s ago%s%s"
          (if t.exact then "" else "about ")
          (plural chunks "chunk" "chunks")
          (isize bytes)
          (plural manifests "manifest" "manifests")
          (duration ago)
          (if t.refreshing then ", counting again" else "")
          failed
    | _ when t.refreshing -> "counting; ask again for the result" ^ failed
    | _ ->
        "not counted" ^ Option.fold ~none:"" ~some:(fun e -> ": " ^ e) t.error

let backend b (be : backend) =
  Printf.bprintf b "  Backend %s (%s, %s)%s\n" be.name be.kind be.role
    (String.concat ""
       (List.filter_map
          (fun (k, v) ->
            if v = "***" then None else Some (Printf.sprintf "  %s %s" k v))
          be.config));
  Option.iter (row b "    " "link") be.link;
  (match (be.health, be.reach) with
    | Down d, _ ->
        row b "    " "HELD DOWN"
          (Printf.sprintf "for %s after %s (%s)" (duration d.held_for)
             (plural d.failures "failure" "failures")
             d.reason)
    | Up, Reachable r ->
        row b "    " "reachable" (Printf.sprintf "yes (%.0f ms)" r.latency_ms)
    | Up, Unreachable e -> row b "    " "UNREACHABLE" e);
  (match be.corrupted with
    | Not_checked why ->
        row b "    " "corrupted"
          ("not checked" ^ if why = "" then "" else " — " ^ why)
    | Checked { chunks = 0; _ } -> ()
    | Checked c ->
        row b "    " "CORRUPTED"
          (plural c.chunks "chunk" "chunks"
          ^ if c.truncated then " or more" else ""));
  Option.iter
    (fun (d : disk) ->
      row b "    " "disk"
        (Printf.sprintf "%s free of %s" (isize d.free_bytes)
           (isize d.total_bytes)))
    be.disk;
  Option.iter
    (fun (c : copies) ->
      if c.owed > 0 then (
        row b "    " "copies"
          (Printf.sprintf "%s owed%s, %.1f/s"
             (plural c.owed "object" "objects")
             (if c.parked > 0 then Printf.sprintf " (%d parked)" c.parked
              else "")
             c.rate);
        stalled b "    " "copies" c.stalled;
        Option.iter
          (fun (j : copy_job) ->
            row b "    " "sending"
              (Printf.sprintf "%s%s%s, %s%s"
                 (shorten (Option.value ~default:j.job j.path))
                 (Option.fold ~none:""
                    ~some:(fun s -> " (" ^ isize s ^ ")")
                    j.size)
                 (if j.chunks > 0 then
                    Printf.sprintf ": chunk %d of %d" j.checked j.chunks
                  else "")
                 (if j.sent = 0 then "checking what the copy holds"
                  else isize j.sent ^ " sent")
                 (Option.fold ~none:""
                    ~some:(fun e -> ", done in at most " ^ duration e)
                    j.eta)))
          c.current);
      List.iter
        (fun path ->
          row b "    " "UNREADABLE JOB"
            (Printf.sprintf
               "a copy job cannot be read; run tsync mirror, then delete %s"
               path))
        c.set_aside)
    be.copies;
  Option.iter (traffic b "    ") be.traffic;
  Option.iter (fun t -> row b "    " "contents" (totals t)) be.totals

let domain b = function
  | Unanswered name -> Printf.bprintf b "\nDomain %s  NOT ANSWERING\n" name
  | Answered d ->
      Printf.bprintf b "\nDomain %s\n" d.name;
      settings b d.settings;
      cache b d.cache;
      sync b d;
      queues b d.queues;
      List.iter (frontend b) d.frontends;
      List.iter (backend b) d.backends

let swapped bytes = if bytes > 0 then ", swapped " ^ isize bytes else ""

let memory (u : usage) =
  Printf.sprintf "private %s (heap %s%s%s), mapped files %s%s"
    (isize u.private_bytes) (isize u.heap_bytes)
    (Option.fold ~none:"" ~some:(fun s -> ", stacks " ^ isize s) u.stacks_bytes)
    (Option.fold ~none:""
       ~some:(fun a -> ", anonymous " ^ isize a)
       u.anonymous_bytes)
    (Option.fold ~none:"?" ~some:isize u.file_backed_bytes)
    (swapped u.swapped_bytes)

(* A process's report, when it answered every question: one with an error is
   NOT ANSWERING even if part of it answered. *)
let answering (p : process) =
  match (p.self, p.error) with Some s, None -> Some s | _ -> None

(* A process's own RAM: its anonymous memory, the heap and malloc'd buffers.
   Private file pages are left out, being page cache the kernel frees on
   demand, as are shared libraries. *)
let own_ram (u : usage) =
  Option.value u.anonymous_bytes ~default:u.private_bytes

let processes_heading b (m : machine) =
  let answered = List.filter_map answering m.processes in
  let silent =
    List.length (List.filter (fun (p : process) -> p.error <> None) m.processes)
  in
  let total f = List.fold_left (fun n (s : self) -> n + f s.usage) 0 answered in
  Printf.bprintf b "\nProcesses%s%s\n"
    (if answered = [] then ""
     else
       Printf.sprintf " — private RAM %s in all%s"
         (isize (total own_ram))
         (swapped (total (fun u -> u.swapped_bytes))))
    (if silent = 0 then ""
     else
       Printf.sprintf "%s%s not answering"
         (if answered = [] then " — " else ", ")
         (plural silent "process" "processes"))

(* A lessee's or Local process's own view: the rate its budget admits at. *)
let own_uplink b (l : Uplink.link_status) =
  match l.mode with
    | `Owner -> ()
    | (`Leased | `Local) as mode ->
        row b "    " ("uplink " ^ l.name)
          (Printf.sprintf "%s %s, %s in flight%s" (rate l.rate)
             (if mode = `Leased then "leased" else "run locally")
             (isize l.in_flight)
             (if l.waiting > 0 then Printf.sprintf ", %d waiting" l.waiting
              else ""))

let listener b (l : listener) =
  row b "    " "listener"
    (String.concat ", "
       (some_list
          [
            Option.map (Printf.sprintf "port %d") l.port;
            (if l.tls then Some "TLS" else None);
            Some
              (Printf.sprintf "%d in flight (%d data)" l.in_flight
                 l.data_in_flight);
            (if l.shares_in_flight > 0 then
               Some
                 (Printf.sprintf "%d of %d share responses" l.shares_in_flight
                    l.shares_max)
             else None);
            Some
              (Printf.sprintf "read %s, written %s" (isize l.bytes_read)
                 (isize l.bytes_written));
          ]));
  match List.filter (fun (_, n) -> n > 0) l.requests with
    | [] -> ()
    | counted ->
        row b "    " "requests"
          (String.concat ", "
             (List.map (fun (k, n) -> Printf.sprintf "%s %d" k n) counted))

let process b (p : process) =
  Printf.bprintf b "  %-12s %s\n" p.role
    (String.concat "  "
       (some_list
          [
            Some
              (Option.fold ~none:"pid -" ~some:(Printf.sprintf "pid %d") p.pid);
            Option.map
              (fun (s : self) -> "up " ^ duration s.server.uptime)
              (answering p);
            Option.map
              (fun (s : self) ->
                Printf.sprintf "%.1f%% cpu" s.usage.cpu_percent)
              (answering p);
            (if p.serves = [] then None else Some (String.concat ", " p.serves));
          ]));
  match (answering p, p.error) with
    | _, Some e -> row b "    " "NOT ANSWERING" e
    | Some s, None ->
        row b "    " "memory" (memory s.usage);
        Option.iter (traffic b "    ") s.traffic;
        Option.iter (listener b) s.listener;
        List.iter (own_uplink b) s.uplinks;
        List.iter
          (fun (p : pool) ->
            if p.waiting > 0 then
              row b "    " "waiting"
                (Printf.sprintf "%d for %s (%d of %d in use)" p.waiting p.name
                   p.in_flight p.max))
          s.pools
    | None, None -> ()

let state_name = function
  | `Ramping -> "ramping"
  | `Steady -> "steady"
  | `Backing_off -> "backing off"
  | `Leased -> "leased"

let limit_name : Uplink.limit -> string = function
  | Configured -> "configured"
  | Measured -> "measured"
  | Estimating -> "estimating"

let uplinks b (m : machine) =
  let role pid =
    match List.find_opt (fun (p : process) -> p.pid = Some pid) m.processes with
      | Some p -> ( p.role ^ match p.serves with [d] -> " " ^ d | _ -> "")
      | None -> Printf.sprintf "pid %d" pid
  in
  if m.uplinks <> [] then (
    Printf.bprintf b "\nUplinks\n";
    List.iter
      (fun (l : Uplink.link_status) ->
        Printf.bprintf b "  %-10s %s, %s (%s)\n" l.name (state_name l.state)
          (rate l.rate) (limit_name l.limit);
        row b "    " "measured"
          (Printf.sprintf
             "sent %s, capacity %s, queueing %.0f ms over a baseline of %s"
             (rate l.achieved)
             (Option.fold ~none:"not measured yet" ~some:rate l.capacity)
             l.queueing_delay_ms
             (Option.fold ~none:"?" ~some:(Printf.sprintf "%.0f ms")
                l.base_delay_ms));
        if l.in_flight > 0 || l.waiting > 0 then
          row b "    " "in flight"
            (Printf.sprintf "%s, %d waiting" (isize l.in_flight) l.waiting);
        if l.lessees <> [] then
          row b "    " "shares"
            (String.concat ", "
               (List.map
                  (fun (x : Uplink.lessee_status) ->
                    Printf.sprintf "%s %s%s" (role x.pid) (rate x.rate)
                      (if x.waiting > 0 then
                         Printf.sprintf " (%d waiting)" x.waiting
                       else ""))
                  l.lessees)))
      m.uplinks)

let jobs b (m : machine) =
  if m.jobs <> [] then (
    Printf.bprintf b "\nJobs\n";
    List.iter
      (fun (j : job) ->
        Printf.bprintf b "  %s%s (pid %d)%s\n" j.kind
          (Option.fold ~none:"" ~some:(fun d -> " " ^ d) j.domain)
          j.pid
          (match (j.state, j.progress) with
            | `Failed, _ ->
                ": FAILED"
                ^ Option.fold ~none:"" ~some:(fun e -> " " ^ e) j.error
            | `Done, _ -> ": done"
            | `Running, Some p ->
                Printf.sprintf ": %d of %d%s%s" p.finished p.total
                  (Option.fold ~none:""
                     ~some:(fun e -> ", " ^ duration e ^ " left")
                     p.eta)
                  (Option.fold ~none:"" ~some:(fun s -> "; " ^ s) j.step)
            | `Running, None ->
                Option.fold ~none:"" ~some:(fun s -> ": " ^ s) j.step))
      m.jobs)

let shown_warnings = 10

let warnings b ~now (m : machine) =
  if m.warnings <> [] then (
    Printf.bprintf b "\nWarnings (newest first)\n";
    List.iteri
      (fun i (w : warning) ->
        if i < shown_warnings then
          Printf.bprintf b "  %s ago %s %s%s\n"
            (duration (now -. w.last))
            (match w.level with
              | Err -> "ERROR"
              | Warn -> "WARN"
              | Info -> "INFO"
              | Debug -> "DEBUG")
            w.message
            (if w.count > 1 then Printf.sprintf " (×%d)" w.count else ""))
      m.warnings;
    let n = List.length m.warnings in
    if n > shown_warnings then
      Printf.bprintf b "  … and %d more\n" (n - shown_warnings))

let header b (m : machine) =
  let supervisor =
    List.find_map
      (fun (p : process) -> if p.role = "supervisor" then p.self else None)
      m.processes
  in
  Printf.bprintf b "tsync on %s — %s, %s%s%s\n" m.host
    (plural (List.length m.domains) "domain" "domains")
    (plural (List.length m.processes) "process" "processes")
    (Option.fold ~none:""
       ~some:(fun (s : self) -> ", up " ^ duration s.server.uptime)
       supervisor)
    (Option.fold ~none:""
       ~some:(Printf.sprintf ", load %.1f")
       (Option.bind supervisor (fun (s : self) -> s.server.load_avg)))

let render ~now m =
  let b = Buffer.create 4096 in
  header b m;
  List.iter (domain b) m.domains;
  if m.processes <> [] then (
    processes_heading b m;
    List.iter (process b) m.processes);
  uplinks b m;
  jobs b m;
  warnings b ~now m;
  Buffer.contents b
