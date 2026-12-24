let backoff n = min 300. (0.5 *. (2. ** float_of_int (min 10 (max 0 (n - 1)))))
let rearm_interval = 60.
let settle_timeout = 60.
let stall_warning = 60.

(* ponytail: one clock for the process, so a queue stuck beside a busy one is
   reported only once the busy one pauses; one per store if that hides a stall. *)
let sent_at = Atomic.make neg_infinity
let sent_bytes () = Atomic.set sent_at (Rt.now ())

let valid_id s =
  s <> ""
  && s.[0] >= '0'
  && s.[0] <= '9'
  && String.for_all
       (fun c ->
         (c >= '0' && c <= '9')
         || (c >= 'a' && c <= 'z')
         || (c >= 'A' && c <= 'Z')
         || c = '-')
       s

let seq = Atomic.make 0

exception Yield

let record_id units_per_second =
  Printf.sprintf "%020Ld-%08d-%d"
    (Int64.of_float (Unix.gettimeofday () *. units_per_second))
    (Atomic.fetch_and_add seq 1 mod 100000000)
    (Pid.self ())

let submission_id () = record_id 1e6

(* durable-queue §4.1: a coarser unit is a smaller number, so it sorts ahead. *)
let urgent_id rank () =
  record_id (match rank with `First -> 1. | `Second -> 1e3)

let submitter_pid id =
  match String.split_on_char '-' id with
    | [_; _; pid] -> int_of_string_opt pid
    | _ -> None

let discard_log_bytes = 4096

(* durable-queue R6, for a record that something else makes up for. *)
let discard_file path =
  let body = Option.value ~default:"" (Fs.read_file_opt path) in
  Log.warn "%s does not decode; discarded, it held %S" path
    (String.sub body 0 (min discard_log_bytes (String.length body)));
  ignore (Fs.release path)

module Records = struct
  type t = {
    dir : string;
    locks : (string, Mutex.t) Hashtbl.t;
    m : Mutex.t;
    mutable set_aside : string list option;
  }

  let open_ dir =
    Fs.mkdir_p dir;
    { dir; locks = Hashtbl.create 16; m = Mutex.create (); set_aside = None }

  let dir t = t.dir
  let path t id = Filename.concat t.dir id

  let record_lock t id =
    Mutex.protect t.m (fun () ->
        match Hashtbl.find_opt t.locks id with
          | Some l -> l
          | None ->
              let l = Mutex.create () in
              Hashtbl.replace t.locks id l;
              l)

  let rec create ?(mint = submission_id) t body =
    let id = mint () in
    match Fs.create_if_absent (path t id) body with
      | `Created -> id
      | `Exists -> create ~mint t body

  let rec create_held ?(mint = submission_id) t body =
    let id = mint () in
    match Fs.create_if_absent_locked (path t id) body with
      | `Created fd -> (id, fd)
      | `Exists -> create_held ~mint t body

  let read_locked t id =
    match Fs.read_file_opt (path t id) with Some b -> `Body b | None -> `Gone

  (* durable-queue: under the record's lock, so a completion cannot release
     the file while it is open, which Windows refuses as access denied. *)
  let read t id = Mutex.protect (record_lock t id) (fun () -> read_locked t id)

  (* A record completed meanwhile is never resurrected. *)
  let update t id f =
    Mutex.protect (record_lock t id) (fun () ->
        match read_locked t id with
          | `Gone -> ()
          | `Body b -> Fs.durable_replace (path t id) (f b))

  let replace t id body =
    Mutex.protect (record_lock t id) (fun () ->
        Fs.durable_replace (path t id) body)

  let complete t id =
    Mutex.protect (record_lock t id) (fun () -> ignore (Fs.release (path t id)));
    Mutex.protect t.m (fun () -> Hashtbl.remove t.locks id)

  let set_aside_name t id =
    let rec pick n =
      let name =
        if n = 1 then id ^ ".bad" else Printf.sprintf "%s.bad.%d" id n
      in
      if Fs.exists (path t name) then pick (n + 1) else name
    in
    pick 1

  (* Another reader may set the same record aside first. *)
  let set_aside t id =
    let name = set_aside_name t id in
    match Fs.opt (fun () -> Fs.unix_rename (path t id) (path t name)) with
      | None -> ()
      | Some () ->
          Fs.fsync_dir t.dir;
          Mutex.protect t.m (fun () ->
              t.set_aside <- Option.map (List.cons name) t.set_aside);
          Log.warn "%s: record %s does not decode; set aside as %s" t.dir id
            name

  let discard t id =
    Mutex.protect (record_lock t id) (fun () -> discard_file (path t id));
    Mutex.protect t.m (fun () -> Hashtbl.remove t.locks id)

  let scan_set_aside t =
    List.filter
      (fun n ->
        String.contains n '.'
        && (not (Names.is_temp_name n))
        && String.length n > 4)
      (Fs.readdir t.dir)
    |> List.filter (fun n ->
        match String.index_opt n '.' with
          | Some i -> valid_id (String.sub n 0 i)
          | None -> false)

  (* The log is listed once: status asks at every poll, and a backlog makes
     the directory large. *)
  let set_aside_records t =
    Mutex.protect t.m (fun () ->
        match t.set_aside with
          | Some names -> names
          | None ->
              let names = scan_set_aside t in
              t.set_aside <- Some names;
              names)
    |> List.map (path t)
    |> List.filter Fs.exists

  let list t = List.filter valid_id (Fs.readdir t.dir)

  (* One atomic rename then a directory fsync: exactly one name exists at every
     instant. *)
  let rekey t id id' =
    Fs.rename_noreplace (path t id) (path t id');
    Fs.fsync_dir t.dir

  (* A submitter holds its record's lock while the record must not run. *)
  let is_held t id =
    match Fs.opt (fun () -> Fs.unix_openfile (path t id) [O_RDONLY] 0) with
      | None -> false
      | Some fd ->
          Fs.with_fd fd (fun fd ->
              if Fs.flock ~block:false fd then (
                Fs.funlock fd;
                false)
              else true)

  (* Pitfall C-7.10: the descriptor is the caller's only once locked. *)
  let hold t id =
    let fd = Fs.openfile (path t id) [O_RDONLY] in
    match Fs.flock ~block:true fd with
      | true -> fd
      | false ->
          Fs.close fd;
          Fail.raise_ Fail.Local "cannot hold %s" id
      | exception e ->
          Fs.close fd;
          raise e
end

type 'job kind = {
  decode : string -> 'job option;
  encode : 'job -> string;
  key : 'job -> string option;
  note : 'job -> Fail.t -> 'job;
  accepts : 'job -> bool;
  undecodable : [ `Set_aside | `Discard ];
}

type failure_note = { attempts : int; last : Fail.t }

type slot = {
  mutable running : string option;
  mutable pending : string option;
  mutable cancel : bool Atomic.t;
  mutable not_before : float;
}

module Ids = Set.Make (String)

module Deadlines = Set.Make (struct
  type t = float * string

  let compare (due, k) (due', k') =
    match Float.compare due due' with 0 -> String.compare k k' | c -> c
end)

(* Ids sort in creation order, so [order]'s minimum is the head.

   A key with a pending job is in [ready] or, until its [not_before], in
   [backoff], and [ready_keys] is their membership. *)
type 'job t = {
  name : string;
  log : Records.t;
  kind : 'job kind;
  ordered : bool;
  workers : int;
  stall_warning : float;
  progress_at : float Atomic.t;
  watched_at : float Atomic.t;
  m : Mutex.t;
  wake : Rt.Signal.t;
  mutable order : Ids.t;
  loaded : (string, unit) Hashtbl.t;
  slots : (string, slot) Hashtbl.t;
  ready : string Queue.t;
  mutable backoff : Deadlines.t;
  ready_keys : (string, unit) Hashtbl.t;
  parked : (string, failure_note) Hashtbl.t;
  failures : (string, failure_note) Hashtbl.t;
  mutable paused : bool;
  mutable started : bool;
  mutable active : int;
  mutable resting : bool;
  mutable outcome_count : int;
  mutable last_failure_at : float;
  mutable run : string -> 'job -> cancel:bool Atomic.t -> unit;
  mutable completed : int;
}

let create ?(workers = 1) ?(stall_warning = stall_warning) ~name ~ordered kind
    log =
  {
    name;
    log;
    kind;
    ordered;
    workers = (if ordered then 1 else max 1 workers);
    stall_warning;
    progress_at = Atomic.make neg_infinity;
    watched_at = Atomic.make neg_infinity;
    m = Mutex.create ();
    wake = Rt.Signal.create ();
    order = Ids.empty;
    loaded = Hashtbl.create 16;
    slots = Hashtbl.create 16;
    ready = Queue.create ();
    backoff = Deadlines.empty;
    ready_keys = Hashtbl.create 16;
    parked = Hashtbl.create 16;
    failures = Hashtbl.create 16;
    paused = false;
    started = false;
    active = 0;
    resting = false;
    outcome_count = 0;
    last_failure_at = neg_infinity;
    run = (fun _ _ ~cancel:_ -> ());
    completed = 0;
  }

let slot_key t id job =
  if t.ordered then id else Option.value ~default:id (t.kind.key job)

let get_slot t k =
  match Hashtbl.find_opt t.slots k with
    | Some s -> s
    | None ->
        let s =
          {
            running = None;
            pending = None;
            cancel = Atomic.make false;
            not_before = 0.;
          }
        in
        Hashtbl.replace t.slots k s;
        s

(* Must hold [t.m]. *)
let enqueue_ready t ~now k =
  if not (Hashtbl.mem t.ready_keys k) then (
    Hashtbl.replace t.ready_keys k ();
    match Hashtbl.find_opt t.slots k with
      | Some s when s.not_before > now ->
          t.backoff <- Deadlines.add (s.not_before, k) t.backoff
      | _ -> Queue.push k t.ready)

let progressed t = Atomic.set t.progress_at (Rt.now ())

(* Must hold [t.m]. *)
let take t id job =
  if not (Hashtbl.mem t.loaded id) then (
    if Hashtbl.length t.loaded = 0 then progressed t;
    Hashtbl.replace t.loaded id ();
    if t.ordered then t.order <- Ids.add id t.order
    else (
      let k = slot_key t id job in
      let s = get_slot t k in
      match s.running with
        | Some _ ->
            Atomic.set s.cancel true;
            Option.iter
              (fun old ->
                Records.complete t.log old;
                Hashtbl.remove t.loaded old)
              s.pending;
            s.pending <- Some id
        | None ->
            (match s.pending with
              | Some old when old < id ->
                  Records.complete t.log old;
                  Hashtbl.remove t.loaded old;
                  s.pending <- Some id
              | Some _ ->
                  Records.complete t.log id;
                  Hashtbl.remove t.loaded id
              | None -> s.pending <- Some id);
            enqueue_ready t ~now:(Rt.now ()) k))

(* durable-queue R6: a record that cannot be read stays in place for a later
   attempt. *)
let decode_record t id =
  match Records.read t.log id with
    | `Gone -> `Gone
    | `Body b -> (
        match t.kind.decode b with
          | Some j -> `Job j
          | None ->
              (match t.kind.undecodable with
                | `Set_aside -> Records.set_aside t.log id
                | `Discard -> Records.discard t.log id);
              `Gone)
    | exception ((Stop.Stopping | Rt.Cancelled) as e) -> raise e
    | exception e -> `Unreadable (Fail.classify e)

let adopt t id =
  match decode_record t id with
    | `Job job when t.kind.accepts job ->
        Mutex.protect t.m (fun () -> take t id job);
        Rt.Signal.broadcast t.wake
    | `Unreadable fl ->
        Log.warn "%s: cannot read %s, left for a later rescan: %s" t.name id
          (Fail.to_string fl)
    | _ -> ()

let post ?mint t job =
  let id = Records.create ?mint t.log (t.kind.encode job) in
  Mutex.protect t.m (fun () -> take t id job);
  Rt.Signal.broadcast t.wake;
  id

(* Records a submitter still holds are skipped until a later rescan, and a
   submitter's records are adopted in id order. *)
let rescan ?(rekey : (string -> string option) option) t =
  let held_pids = Hashtbl.create 4 in
  List.iter
    (fun id ->
      let loaded =
        Mutex.protect t.m (fun () ->
            Hashtbl.mem t.loaded id || Hashtbl.mem t.parked id)
      in
      if not loaded then (
        let pid = submitter_pid id in
        let blocked =
          match pid with Some p -> Hashtbl.mem held_pids p | None -> false
        in
        try
          if blocked || Records.is_held t.log id then
            Option.iter (fun p -> Hashtbl.replace held_pids p ()) pid
          else (
            let id =
              match Option.bind rekey (fun f -> f id) with
                | Some id' ->
                    Records.rekey t.log id id';
                    id'
                | None -> id
            in
            adopt t id)
        with
          | (Stop.Stopping | Rt.Cancelled) as e -> raise e
          | e ->
              Log.warn "%s: cannot read %s, left for a later rescan: %s" t.name
                id (Printexc.to_string e)))
    (Records.list t.log)

let rearm t =
  let ps =
    Mutex.protect t.m (fun () ->
        let l = List.of_seq (Hashtbl.to_seq_keys t.parked) in
        Hashtbl.reset t.parked;
        List.sort compare l)
  in
  List.iter (adopt t) ps;
  List.length ps

let pause t = Mutex.protect t.m (fun () -> t.paused <- true)

let resume t =
  progressed t;
  Mutex.protect t.m (fun () -> t.paused <- false);
  Rt.Signal.broadcast t.wake

let overtaken t id =
  Mutex.protect t.m (fun () ->
      (not t.paused)
      && Ids.to_seq t.order
         |> Seq.take_while (fun other -> other < id)
         |> Seq.exists (fun other -> not (Hashtbl.mem t.failures other)))

let is_paused t = Mutex.protect t.m (fun () -> t.paused)

let count_failure t id fl =
  Mutex.protect t.m (fun () ->
      let n =
        match Hashtbl.find_opt t.failures id with
          | Some f -> f.attempts
          | None -> 0
      in
      let note = { attempts = n + 1; last = fl } in
      Hashtbl.replace t.failures id note;
      t.last_failure_at <- Rt.now ();
      note)

let note_failure t id fl =
  let note = count_failure t id fl in
  (try
     Records.update t.log id (fun b ->
         match t.kind.decode b with
           | Some j -> t.kind.encode (t.kind.note j fl)
           | None -> b)
   with e ->
     Log.warn "%s: cannot note the failure of %s: %s" t.name id
       (Printexc.to_string e));
  note

(* Holding [t.m]. *)
let forget_locked t id =
  Hashtbl.remove t.loaded id;
  Hashtbl.remove t.failures id

let forget t id = Mutex.protect t.m (fun () -> forget_locked t id)

let done_ t id =
  Records.complete t.log id;
  Mutex.protect t.m (fun () ->
      t.completed <- t.completed + 1;
      t.outcome_count <- t.outcome_count + 1);
  forget t id

let failed t id e =
  let fl = Fail.classify e in
  let note = note_failure t id fl in
  Mutex.protect t.m (fun () -> t.outcome_count <- t.outcome_count + 1);
  let retryable =
    Fail.retryable fl.kind && not (t.ordered && fl.kind = Unexplained)
  in
  let retryable = retryable || ((not t.ordered) && fl.kind = Unexplained) in
  if retryable then (
    Log.info "%s: %s failed (%s), retrying" t.name id (Fail.to_string fl);
    `Retry
      (Float.max (backoff note.attempts)
         (Option.value ~default:0. fl.retry_after)))
  else (
    Log.warn "%s: %s parked: %s" t.name id (Fail.to_string fl);
    Mutex.protect t.m (fun () ->
        Hashtbl.remove t.loaded id;
        Hashtbl.replace t.parked id note);
    `Parked)

(* One job, to one outcome (durable-queue §4.6). *)
let run_one t id job cancel =
  progressed t;
  Fun.protect ~finally:(fun () -> progressed t) @@ fun () ->
  match t.run id job ~cancel with
    | () | (exception Rt.Cancelled) -> (
        match done_ t id with
          | () -> `Done
          | exception Stop.Stopping ->
              forget t id;
              `Stopping
          | exception e -> failed t id e)
    | exception Stop.Stopping ->
        forget t id;
        `Stopping
    | exception Yield -> `Retry 0.
    | exception e -> failed t id e

let unreadable t id fl =
  let note = count_failure t id fl in
  Log.warn "%s: cannot read %s, retrying: %s" t.name id (Fail.to_string fl);
  backoff note.attempts

let wait_work ?since t =
  if Stop.requested () then raise Stop.Stopping;
  Rt.first
    [
      (fun () -> Rt.Signal.wait ?since t.wake);
      (fun () ->
        Stop.wait ();
        raise Stop.Stopping);
    ]

(* The head of an ordered queue waits for its next attempt: it is not due. *)
let rest t seconds =
  let set resting = Mutex.protect t.m (fun () -> t.resting <- resting) in
  set true;
  Stop.sleep seconds;
  progressed t;
  set false

let ordered_worker t =
  let rec loop () =
    (* §4.8: under a stop, no new job is taken. *)
    Stop.check ();
    let since = Rt.Signal.version t.wake in
    let head =
      Mutex.protect t.m (fun () ->
          if t.paused then None else Ids.min_elt_opt t.order)
    in
    match head with
      | None ->
          wait_work ~since t;
          loop ()
      | Some id -> (
          let drop () =
            Mutex.protect t.m (fun () -> t.order <- Ids.remove id t.order)
          in
          match decode_record t id with
            | `Gone ->
                drop ();
                forget t id;
                loop ()
            | `Unreadable fl ->
                rest t (unreadable t id fl);
                loop ()
            | `Job job -> (
                Mutex.protect t.m (fun () -> t.active <- 1);
                let r = run_one t id job (Atomic.make false) in
                Mutex.protect t.m (fun () -> t.active <- 0);
                match r with
                  | `Done | `Parked ->
                      drop ();
                      loop ()
                  | `Stopping -> ()
                  | `Retry d ->
                      rest t d;
                      loop ()))
  in
  try loop () with Stop.Stopping -> ()

let keyed_worker t =
  (* A record ready while paused waits for the resume: nothing else would end
     the wait, and looping at once spins a core. *)
  let next () =
    Mutex.protect t.m (fun () ->
        if t.paused then `Wait infinity
        else (
          let now = Rt.now () in
          let rec release_due () =
            match Deadlines.min_elt_opt t.backoff with
              | Some ((due, k) as e) when due <= now ->
                  t.backoff <- Deadlines.remove e t.backoff;
                  Queue.push k t.ready;
                  release_due ()
              | _ -> ()
          in
          (* A key whose backoff ended queues behind the keys already ready; a
             running key is dropped, as its finish queues it again. *)
          let rec pick () =
            match Queue.take_opt t.ready with
              | None -> (
                  match Deadlines.min_elt_opt t.backoff with
                    | Some (due, _) -> `Wait (due -. now)
                    | None -> `Wait infinity)
              | Some k -> (
                  Hashtbl.remove t.ready_keys k;
                  match Hashtbl.find_opt t.slots k with
                    | Some ({ running = None; pending = Some id; _ } as s)
                      when s.not_before <= now ->
                        s.running <- Some id;
                        s.pending <- None;
                        s.cancel <- Atomic.make false;
                        t.active <- t.active + 1;
                        `Job (k, s, id)
                    | Some { running = None; pending = Some _; _ } ->
                        enqueue_ready t ~now k;
                        pick ()
                    | _ -> pick ())
          in
          release_due ();
          pick ()))
  in
  let finish k s ~requeue =
    Mutex.protect t.m (fun () ->
        s.running <- None;
        t.active <- t.active - 1;
        if s.pending <> None then enqueue_ready t ~now:(Rt.now ()) k;
        if s.pending = None && s.running = None then Hashtbl.remove t.slots k;
        ignore requeue);
    Rt.Signal.broadcast t.wake
  in
  let rec loop () =
    Stop.check ();
    let since = Rt.Signal.version t.wake in
    match next () with
      | `Wait delay ->
          if delay < infinity && delay > 0. then
            ignore
              (Rt.first
                 [(fun () -> Stop.sleep delay); (fun () -> wait_work ~since t)])
          else wait_work ~since t;
          loop ()
      | `Job (k, s, id) ->
          (* Pitfall C-7.10: the slot is finished once, on every path; a record
             that fails to decode is retried like an unreadable one. *)
          let requeue = ref false and stopping = ref false in
          Fun.protect
            ~finally:(fun () -> finish k s ~requeue:!requeue)
            (fun () ->
              let outcome =
                match decode_record t id with
                  | `Gone ->
                      forget t id;
                      `Done
                  | `Unreadable fl -> `Retry (unreadable t id fl)
                  | `Job job -> run_one t id job s.cancel
                  | exception ((Stop.Stopping | Rt.Cancelled) as e) -> raise e
                  | exception e -> `Retry (unreadable t id (Fail.classify e))
              in
              match outcome with
                | `Done | `Parked -> ()
                | `Stopping -> stopping := true
                | `Retry d ->
                    requeue := true;
                    let superseded =
                      Mutex.protect t.m (fun () ->
                          s.not_before <- Rt.now () +. d;
                          if s.pending = None then (
                            s.pending <- Some id;
                            false)
                          else (
                            forget_locked t id;
                            true))
                    in
                    (* A newer job replaced it; a record left behind is
                       adopted again by the next rescan. *)
                    if superseded then (
                      try Records.complete t.log id
                      with e when not (Rt.is_cancelled e) ->
                        Log.warn "%s: cannot complete %s: %s" t.name id
                          (Printexc.to_string e)));
          if not !stopping then loop ()
  in
  try loop () with Stop.Stopping -> ()

(* The clock runs on while the machine sleeps, so a watcher that overslept says
   nothing moved because nothing ran. *)
let overslept t = Rt.now () -. Atomic.get t.watched_at > 0.75 *. t.stall_warning

(* A job waiting for its backoff is not due, so it is no sign of a stall. *)
let stalled t =
  let due =
    Mutex.protect t.m (fun () ->
        t.started && (not t.paused)
        && (t.active > 0
           || (not (Queue.is_empty t.ready))
           || (t.ordered && (not t.resting) && not (Ids.is_empty t.order))))
  in
  let quiet =
    Rt.now () -. Float.max (Atomic.get t.progress_at) (Atomic.get sent_at)
  in
  if
    due && quiet >= t.stall_warning
    && (not (overslept t))
    && not (Stop.requested ())
  then Some quiet
  else None

(* Warns once per stall. *)
let watch_stalls t =
  let rec loop ~warned =
    Atomic.set t.watched_at (Rt.now ());
    Stop.sleep (t.stall_warning /. 4.);
    if overslept t then progressed t;
    let quiet = stalled t in
    Option.iter
      (fun quiet ->
        if not warned then
          Log.warn "%s: stalled: jobs are waiting and nothing moved for %.0fs"
            t.name quiet)
      quiet;
    loop ~warned:(quiet <> None)
  in
  try loop ~warned:false with Stop.Stopping -> ()

let start ?(paused = false) ?rekey t run =
  t.run <- run;
  t.paused <- paused;
  rescan ?rekey t;
  if not t.started then (
    t.started <- true;
    for _ = 1 to t.workers do
      Rt.spawn ~name:t.name (fun () ->
          if t.ordered then ordered_worker t else keyed_worker t)
    done;
    Rt.spawn ~name:(t.name ^ " stalls") (fun () -> watch_stalls t))

let pending t = Mutex.protect t.m (fun () -> Hashtbl.length t.loaded)

let idle t =
  Mutex.protect t.m (fun () -> Hashtbl.length t.loaded = 0 && t.active = 0)

let parked t =
  Mutex.protect t.m (fun () ->
      List.sort compare (List.of_seq (Hashtbl.to_seq t.parked)))

let retrying t =
  Mutex.protect t.m (fun () ->
      Hashtbl.fold
        (fun id n acc ->
          if Hashtbl.mem t.loaded id then (id, n) :: acc else acc)
        t.failures []
      |> List.sort compare)

let running t =
  Mutex.protect t.m (fun () ->
      Hashtbl.fold
        (fun _ s acc ->
          match s.running with Some id -> id :: acc | None -> acc)
        t.slots [])

let loaded t =
  Mutex.protect t.m (fun () ->
      List.sort compare (List.of_seq (Hashtbl.to_seq_keys t.loaded)))

let completed t = Mutex.protect t.m (fun () -> t.completed)

let cancel_key t k =
  Mutex.protect t.m (fun () ->
      match Hashtbl.find_opt t.slots k with
        | Some s -> Atomic.set s.cancel true
        | None -> ())

(* Returns once idle, not running, paused, or once a failure was noted after
   the settle began; under a stop, once the jobs then running have finished
   (§4.8: a stop takes no new job and cancels none). A cancelled wait ends. *)
let settle ?(timeout = settle_timeout) t =
  let began = Rt.now () in
  let deadline = began +. timeout in
  let rec loop () =
    let stop =
      Mutex.protect t.m (fun () ->
          (Hashtbl.length t.loaded = 0 && t.active = 0)
          || (not t.started) || t.paused || t.last_failure_at >= began
          || Seq.for_all (Hashtbl.mem t.parked) (Hashtbl.to_seq_keys t.loaded)
          || (Stop.requested () && t.active = 0))
    in
    if stop || Rt.now () >= deadline then ()
    else (
      match Rt.sleep 0.05 with () -> loop () | exception Rt.Cancelled -> ())
  in
  loop ()
