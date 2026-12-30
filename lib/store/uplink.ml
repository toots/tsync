open Tsync_core
module Law = Uplink_law
module Lease = Uplink_lease

let burst_seconds = 2.
let stall_timeout = 60.
let window_safety = 0.5
let request_overhead = 1024
let slice_time = 0.01
let blocked_fraction = 0.5
let min_slice = 4096
let missed_before_local = 3
let renewal_timeout = 1.
let local_retry = 30.
let state_save_interval = 60.

module Budget = struct
  type t = {
    mutable rate : float;
    mutable tokens : float;
    mutable filled_at : float;
    mutable in_flight : int;
  }

  let burst t = t.rate *. burst_seconds
  let window t = t.rate *. stall_timeout *. window_safety

  let create ~rate ~now =
    let rate = Float.max 1. rate in
    { rate; tokens = rate *. burst_seconds; filled_at = now; in_flight = 0 }

  let refill t ~now =
    if now > t.filled_at then (
      t.tokens <-
        Float.min (burst t) (t.tokens +. (t.rate *. (now -. t.filled_at)));
      t.filled_at <- now)

  (* A body larger than the bucket needs only a full one; the excess is debt. *)
  let asks t b = Float.min (float_of_int b) (burst t)

  (* §4.1: a chunk pays for its bytes slice by slice, through [spend]. *)
  let bill ~chunk b = if chunk then request_overhead else b
  let fits t b = t.in_flight = 0 || float_of_int (t.in_flight + b) <= window t

  let admits t ~now ~chunk b =
    refill t ~now;
    t.tokens >= asks t (bill ~chunk b) && fits t b

  let take t ~now ~chunk b =
    refill t ~now;
    t.tokens <- t.tokens -. float_of_int (bill ~chunk b);
    t.in_flight <- t.in_flight + b

  let spends t ~now s =
    refill t ~now;
    t.tokens >= asks t s

  let spend t ~now s =
    refill t ~now;
    t.tokens <- t.tokens -. float_of_int s

  let slice t ~remaining =
    min remaining (max min_slice (int_of_float (t.rate *. slice_time)))

  let release t b = t.in_flight <- max 0 (t.in_flight - b)

  let wait_for t ~now b =
    refill t ~now;
    Float.max 0. ((asks t b -. t.tokens) /. t.rate)

  let set_rate t ~now r =
    refill t ~now;
    t.rate <- Float.max 1. r;
    t.tokens <- Float.min t.tokens (burst t)

  let rate t = t.rate
  let in_flight t = t.in_flight
  let window_bytes t = window t
end

type settings = { enabled : bool; law : Law.settings }
type waiter = { bytes : int; wake : (unit, exn) result Rt.Promise.t }

type probe = {
  store : string;
  run : unit -> Store.stamp option;
  health : Health.t;
}

type lessee = {
  mutable report : Lease.report;
  mutable seen : float;
  mutable grant : float;
}

(* The time tickets spent in the transport since [since], summed over them, as
   of [at]; [open_] of them are there still. *)
type writes = {
  mutable open_ : int;
  mutable seconds : float;
  mutable at : float;
  mutable since : float;
}

type gate = {
  name : string;
  settings : Law.settings;
  m : Mutex.t;
  budget : Budget.t;
  first : waiter Queue.t;
  chunks : waiter Queue.t;
  slices : waiter Queue.t;
  mutable armed : bool;
  mutable law : Law.t;
  mutable used : bool;
  mutable held_back : bool;
  writes : writes;
  mutable drops : int;
  mutable completed_since : float;
  mutable probes : probe list;
  mutable last_timeouts : int;
  lessees : (int, lessee) Hashtbl.t;
  mutable lessee_completed : float;
  mutable lessee_timeouts : int;
  mutable own_grant : float;
}

type t = Open | Governed of gate

(* [uncounted] of the [taken] bytes are not yet in the law's throughput, which
   is up to date as of [counted_at]; [slice] is the one being written.

   [writing] while the transport has a slice that more will follow: after the
   last one, the wait is for the answer. *)
type ticket = {
  taken : int;
  chunk : bool;
  mutable uncounted : int;
  mutable counted_at : float;
  mutable slice : int;
  mutable writing : bool;
}

let ticket ~chunk taken =
  {
    taken;
    chunk;
    uncounted = taken;
    counted_at = Rt.now ();
    slice = 0;
    writing = false;
  }

type mode = Owner | Leased | Local

(* Process-wide governor state (§3), guarded by [proc_m]. *)
type proc = {
  mutable mode : mode;
  mutable missed : int;
  mutable retry_at : float;
  mutable interval : float;
  mutable renew : (Lease.request -> Lease.answer option) option;
  mutable state_file : string option;
  mutable saved : (string * (float * float)) list;
  mutable saved_at : float;
  mutable ticking : bool;
  mutable settings_for : (string -> settings) option;  (** set by {!own} *)
}

let proc =
  {
    mode = Local;
    missed = 0;
    retry_at = 0.;
    interval = Law.tick_interval;
    renew = None;
    state_file = None;
    saved = [];
    saved_at = 0.;
    ticking = false;
    settings_for = None;
  }

let proc_m = Mutex.create ()
let none = Open
let links : (string, t) Hashtbl.t = Hashtbl.create 4
let links_m = Mutex.create ()

let governed () =
  Mutex.protect links_m (fun () ->
      Hashtbl.fold
        (fun _ t acc -> match t with Governed g -> g :: acc | Open -> acc)
        links [])

let new_law name settings ~now =
  match List.assoc_opt name proc.saved with
    | Some (capacity, saved_at) ->
        Law.restore settings ~now ~capacity
          ~saved_at:(Rt.now () -. (Unix.gettimeofday () -. saved_at))
    | None -> Law.create settings ~now

let create_gate name settings =
  let now = Rt.now () in
  let law = Mutex.protect proc_m (fun () -> new_law name settings ~now) in
  {
    name;
    settings;
    m = Mutex.create ();
    budget = Budget.create ~rate:(Law.rate law) ~now;
    first = Queue.create ();
    chunks = Queue.create ();
    slices = Queue.create ();
    armed = false;
    law;
    used = false;
    held_back = false;
    writes = { open_ = 0; seconds = 0.; at = now; since = now };
    drops = 0;
    completed_since = 0.;
    probes = [];
    last_timeouts = 0;
    lessees = Hashtbl.create 4;
    lessee_completed = 0.;
    lessee_timeouts = 0;
    own_grant = Law.rate law;
  }

let link name s =
  Mutex.protect links_m (fun () ->
      match Hashtbl.find_opt links name with
        | Some t -> t
        | None ->
            let t =
              if s.enabled then Governed (create_gate name s.law) else Open
            in
            Hashtbl.replace links name t;
            t)

(* §4.3: three FIFO lines, served first, then chunks, then slices. *)
type line = First | Chunk | Slice

let queue g = function
  | First -> g.first
  | Chunk -> g.chunks
  | Slice -> g.slices

let waiting_in g =
  Queue.length g.first + Queue.length g.chunks + Queue.length g.slices

let ready g line bytes =
  let now = Rt.now () in
  match line with
    | First -> Budget.admits g.budget ~now ~chunk:false bytes
    | Chunk -> Budget.admits g.budget ~now ~chunk:true bytes
    | Slice -> Budget.spends g.budget ~now bytes

let charge g line bytes =
  let now = Rt.now () in
  match line with
    | First -> Budget.take g.budget ~now ~chunk:false bytes
    | Chunk -> Budget.take g.budget ~now ~chunk:true bytes
    | Slice -> Budget.spend g.budget ~now bytes

(* Only a completion can admit it, and a completion needs slices to go. *)
let window_bound g line w =
  match line with
    | First | Chunk -> not (Budget.fits g.budget w.bytes)
    | Slice -> false

let before = function First -> [] | Chunk -> [First] | Slice -> [First; Chunk]

(* Whether a waiter on [line] may go past what waits on the lines before it:
   only a slice passes, and only a head held by the window. *)
let unblocked g line =
  List.for_all
    (fun l ->
      match Queue.peek_opt (queue g l) with
        | None -> true
        | Some w -> line = Slice && window_bound g l w)
    (before line)

let next g =
  List.find_map
    (fun line ->
      match Queue.peek_opt (queue g line) with
        | Some w when unblocked g line && ready g line w.bytes -> Some (line, w)
        | _ -> None)
    [First; Chunk; Slice]

(* Called under [g.m]. *)
let rec pump g =
  match next g with
    | Some (line, w) ->
        ignore (Queue.pop (queue g line));
        if Rt.Promise.try_resolve w.wake (Ok ()) then charge g line w.bytes;
        pump g
    | None -> ()

(* One timer at most; a head held by the window waits for a completion. *)
and arm g =
  let refill_bound =
    List.filter_map
      (fun line ->
        match Queue.peek_opt (queue g line) with
          | Some w when not (window_bound g line w) ->
              let billed =
                match line with
                  | Slice -> w.bytes
                  | First | Chunk -> Budget.bill ~chunk:(line = Chunk) w.bytes
              in
              Some (Budget.wait_for g.budget ~now:(Rt.now ()) billed)
          | _ -> None)
      [First; Chunk; Slice]
  in
  if not g.armed then (
    match refill_bound with
      | [] -> ()
      | delays ->
          g.armed <- true;
          Rt.timer ~execution:`Direct
            (Float.max 0.001 (List.fold_left Float.min infinity delays))
            (fun () ->
              Mutex.protect g.m (fun () ->
                  g.armed <- false;
                  pump g;
                  arm g)))

let line_of ~chunk = if chunk then Chunk else First

let room g line b =
  Queue.is_empty (queue g line) && unblocked g line && ready g line b

let advance w ~now =
  w.seconds <- w.seconds +. (float_of_int w.open_ *. (now -. w.at));
  w.at <- now

(* Called under [g.m]. *)
let set_writing g ticket writing =
  if ticket.writing <> writing then (
    advance g.writes ~now:(Rt.now ());
    ticket.writing <- writing;
    g.writes.open_ <- (g.writes.open_ + if writing then 1 else -1))

(* A slice is SLICE_TIME of the rate, so writes fill a tick only when the
   transport is slower than the governor. *)
let read_blocked w =
  let now = Rt.now () in
  advance w ~now;
  let blocked =
    w.seconds > 0. && w.seconds >= blocked_fraction *. (now -. w.since)
  in
  w.seconds <- 0.;
  w.since <- now;
  blocked

let own_report g ~timeouts ~probes:(probes, one_way) =
  let r =
    {
      Lease.in_flight = Budget.in_flight g.budget;
      completed = g.completed_since;
      timeouts;
      waiting = waiting_in g;
      held_back = g.held_back;
      blocked = read_blocked g.writes;
      probes;
      one_way;
    }
  in
  g.completed_since <- 0.;
  g.held_back <- false;
  r

(* §4.5, under [g.m]. *)
let split g ~mine =
  let rows = Hashtbl.fold (fun pid l acc -> (pid, l) :: acc) g.lessees [] in
  let rows = List.sort compare rows in
  match
    Lease.split ~total:(Law.rate g.law) ~min_rate:g.settings.min_rate
      ~interval:Law.tick_interval
      (mine :: List.map (fun (_, l) -> l.report) rows)
  with
    | own :: grants ->
        List.iter2
          (fun (_, l) grant ->
            l.grant <- grant;
            l.report <- { l.report with held_back = false })
          rows grants;
        g.own_grant <- own;
        Budget.set_rate g.budget ~now:(Rt.now ()) own
    | [] -> ()

let dormant g = (not g.used) && g.probes = [] && Hashtbl.length g.lessees = 0
let lease_ttl () = (3. *. proc.interval) +. Law.probe_timeout

(* Under [g.m]: the probes' timeouts since the last read. *)
let timeouts_since g =
  let total =
    List.fold_left (fun acc p -> acc + Health.timeouts p.health) 0 g.probes
  in
  let fresh = total - g.last_timeouts in
  g.last_timeouts <- total;
  max 0 fresh

(* A Wi-Fi radio naps between probes and holds the first answer for up to a
   beacon interval. The second finds it awake; a queue delays both.

   Both share PROBE_TIMEOUT, and only the first can fail the round. *)
let probe_awake run =
  let once () =
    let t0 = Rt.now () in
    let stamp = run () in
    (Rt.now () -. t0, stamp)
  in
  let first = Rt.with_timeout Law.probe_timeout once in
  match Rt.with_timeout (Law.probe_timeout -. fst first) once with
    | second -> if fst second < fst first then second else first
    | exception e when not (Rt.is_cancelled e) -> first

(* Round trips and one-way delays, as a report carries them.

   An unanswered probe reads as PROBE_TIMEOUT; other failures drop the sample. *)
let probe_round g =
  let probes =
    Mutex.protect g.m (fun () ->
        List.filter (fun p -> not (Health.is_held p.health)) g.probes)
  in
  let samples =
    List.filter_map Fun.id
      (Rt.map_concurrently
         (fun p ->
           match probe_awake p.run with
             | delay, stamp -> Some (p.store, delay, stamp)
             | exception Rt.Timeout -> Some (p.store, Law.probe_timeout, None)
             | exception e when not (Rt.is_cancelled e) -> None)
         probes)
  in
  ( List.map (fun (s, d, _) -> (s, d)) samples,
    List.filter_map
      (fun (s, _, stamp) ->
        Option.map
          (fun (st : Store.stamp) ->
            (s, { Lease.epoch = st.epoch; delay = st.at -. st.sent }))
          stamp)
      samples )

(* Under [g.m]: §4.5, one baseline per path across processes. *)
let observe g ~probes:(probes, one_way) =
  List.iter (fun (s, d) -> Law.observe_delay g.law (`Round_trip s) d) probes;
  List.iter
    (fun (s, (o : Lease.one_way)) ->
      Law.observe_delay g.law (`One_way (s, o.epoch)) o.delay)
    one_way

let pump_and_arm g =
  Mutex.protect g.m (fun () ->
      pump g;
      arm g)

(* §4.6: one step of an Owner or Local process, answering its own report. *)
let step g ~owner =
  let now = Rt.now () in
  let own_timeouts, busy =
    Mutex.protect g.m (fun () ->
        let own_timeouts = timeouts_since g in
        let lc = g.lessee_completed and lt = g.lessee_timeouts in
        g.lessee_completed <- 0.;
        g.lessee_timeouts <- 0;
        Hashtbl.filter_map_inplace
          (fun pid l ->
            if Pid.alive pid && now -. l.seen <= lease_ttl () then Some l
            else None)
          g.lessees;
        if own_timeouts + lt > 0 then Law.timed_out g.law ~now;
        if lc > 0. then Law.completed g.law ~now lc ~elapsed:Law.tick_interval;
        let busy =
          Budget.in_flight g.budget > 0
          || Hashtbl.fold
               (fun _ l b -> b || l.report.in_flight > 0)
               g.lessees false
        in
        (own_timeouts, busy))
  in
  let samples = if busy then probe_round g else ([], []) in
  Mutex.protect g.m (fun () ->
      observe g ~probes:samples;
      let mine = own_report g ~timeouts:own_timeouts ~probes:samples in
      let any p =
        p mine || Hashtbl.fold (fun _ l b -> b || p l.report) g.lessees false
      in
      Law.tick g.law ~now:(Rt.now ()) ~limited:(any Lease.wants)
        ~blocked:(any (fun r -> r.blocked))
        ~busy;
      if owner then split g ~mine
      else Budget.set_rate g.budget ~now:(Rt.now ()) (Law.rate g.law);
      pump g;
      arm g;
      mine)

(* A Leased tick probes only while its own bytes are in flight. *)
let lessee_report g =
  let timeouts, busy =
    Mutex.protect g.m (fun () ->
        (timeouts_since g, Budget.in_flight g.budget > 0))
  in
  let samples = if busy then probe_round g else ([], []) in
  Mutex.protect g.m (fun () -> own_report g ~timeouts ~probes:samples)

let set_mode m =
  Mutex.protect proc_m (fun () ->
      if proc.mode <> m then
        Log.info "uplink: %s"
          (match m with
            | Owner -> "owner"
            | Leased -> "leased"
            | Local -> "local");
      proc.mode <- m;
      if m = Local then proc.retry_at <- Rt.now () +. local_retry)

(* §4.5: Granted, Refused or Unreached; every link is pumped in any case. *)
let renew gates reports =
  match proc.renew with
    | None -> set_mode Local
    | Some call ->
        let request =
          { Lease.pid = Pid.self (); links = reports; flat = false }
        in
        (match
           Rt.within `Direct (fun () ->
               Rt.with_timeout renewal_timeout (fun () -> call request))
         with
          | Some (answer : Lease.answer) ->
              Mutex.protect proc_m (fun () ->
                  proc.missed <- 0;
                  proc.interval <- answer.interval);
              set_mode Leased;
              List.iter
                (fun g ->
                  match List.assoc_opt g.name answer.grants with
                    | Some (grant : Lease.grant) ->
                        Mutex.protect g.m (fun () ->
                            Budget.set_rate g.budget ~now:(Rt.now ()) grant.rate)
                    | None -> ())
                gates
          | None -> set_mode Local
          | exception e when not (Rt.is_cancelled e) ->
              let missed =
                Mutex.protect proc_m (fun () ->
                    proc.missed <- proc.missed + 1;
                    proc.missed)
              in
              if missed >= missed_before_local then set_mode Local);
        List.iter pump_and_arm gates

let save_state () =
  match proc.state_file with
    | None -> ()
    | Some path ->
        let entries =
          List.filter_map
            (fun g ->
              Mutex.protect g.m (fun () ->
                  Option.map
                    (fun c ->
                      ( g.name,
                        `Assoc
                          [
                            ("capacity", `Float c);
                            ("rate", `Float (Law.rate g.law));
                            ("savedAt", `Float (Unix.gettimeofday ()));
                          ] ))
                    (Law.capacity g.law)))
            (governed ())
        in
        (try Fs.replace path (Yojson.Safe.to_string (`Assoc entries))
         with e ->
           Log.warn "uplink: cannot save %s: %s" path (Printexc.to_string e));
        proc.saved_at <- Rt.now ()

let step_all () =
  let gates =
    List.filter
      (fun g -> not (Mutex.protect g.m (fun () -> dormant g)))
      (governed ())
  in
  match Mutex.protect proc_m (fun () -> proc.mode) with
    | Leased ->
        renew gates (List.map (fun g -> (g.name, lessee_report g)) gates)
    | Owner ->
        List.iter (fun g -> ignore (step g ~owner:true)) gates;
        if Rt.now () -. proc.saved_at >= state_save_interval then save_state ()
    | Local ->
        let reports = List.map (fun g -> (g.name, step g ~owner:false)) gates in
        if proc.renew <> None && Rt.now () >= proc.retry_at then (
          Mutex.protect proc_m (fun () ->
              proc.retry_at <- Rt.now () +. local_retry);
          renew gates reports)

let rec ticker () =
  let interval =
    Mutex.protect proc_m (fun () ->
        if proc.mode = Leased then proc.interval else Law.tick_interval)
  in
  Stop.sleep interval;
  (try step_all ()
   with e when not (Rt.is_cancelled e || e = Stop.Stopping) ->
     Log.warn "uplink step: %s" (Printexc.to_string e));
  ticker ()

let ensure_ticking () =
  let start =
    Mutex.protect proc_m (fun () ->
        let start = not proc.ticking in
        proc.ticking <- true;
        start)
  in
  if start then
    Rt.spawn ~name:"uplink" (fun () ->
        try ticker ()
        with Stop.Stopping ->
          if Mutex.protect proc_m (fun () -> proc.mode) = Owner then
            save_state ())

let read_saved path =
  match
    Yojson.Safe.from_string (Option.value ~default:"" (Fs.read_file_opt path))
  with
    | `Assoc l ->
        List.filter_map
          (fun (name, j) ->
            match j with
              | `Assoc f -> (
                  let num k =
                    match List.assoc_opt k f with
                      | Some (`Float x) -> Some x
                      | Some (`Int i) -> Some (float_of_int i)
                      | _ -> None
                  in
                  match (num "capacity", num "savedAt") with
                    | Some c, Some at -> Some (name, (c, at))
                    | _ -> None)
              | _ -> None)
          l
    | _ -> []
    | exception _ -> []

let own ?state_file settings_for =
  let saved = Option.fold ~none:[] ~some:read_saved state_file in
  Mutex.protect proc_m (fun () ->
      proc.state_file <- state_file;
      proc.saved <- saved;
      proc.saved_at <- Rt.now ();
      proc.settings_for <- Some settings_for);
  List.iter
    (fun g ->
      Mutex.protect g.m (fun () ->
          if Law.capacity g.law = None && not g.used then
            g.law <-
              Mutex.protect proc_m (fun () ->
                  new_law g.name g.settings ~now:(Rt.now ()))))
    (governed ());
  set_mode Owner;
  ensure_ticking ()

let lease call =
  Mutex.protect proc_m (fun () ->
      proc.renew <- Some call;
      proc.mode <- Leased)

let renewal (req : Lease.request) =
  match Mutex.protect proc_m (fun () -> (proc.mode, proc.settings_for)) with
    | Owner, Some settings_for ->
        let now = Rt.now () in
        let grants =
          List.filter_map
            (fun (name, (r : Lease.report)) ->
              match link name (settings_for name) with
                | Open -> None
                | Governed g ->
                    Mutex.protect g.m (fun () ->
                        observe g ~probes:(r.probes, r.one_way);
                        g.lessee_completed <- g.lessee_completed +. r.completed;
                        g.lessee_timeouts <- g.lessee_timeouts + r.timeouts;
                        (match Hashtbl.find_opt g.lessees req.pid with
                          | Some l ->
                              l.report <- r;
                              l.seen <- now
                          | None ->
                              Hashtbl.replace g.lessees req.pid
                                { report = r; seen = now; grant = 0. };
                              let mine =
                                {
                                  Lease.idle with
                                  in_flight = Budget.in_flight g.budget;
                                  waiting = waiting_in g;
                                  held_back = g.held_back;
                                }
                              in
                              split g ~mine;
                              pump g;
                              arm g);
                        let l = Hashtbl.find g.lessees req.pid in
                        Some
                          ( name,
                            { Lease.rate = l.grant; limit = Law.limit g.law } )))
            req.links
        in
        ensure_ticking ();
        Some { Lease.interval = Law.tick_interval; grants; flat = req.flat }
    | _ -> None

let attach t ~store ~probe ~health =
  match t with
    | Open -> ()
    | Governed g ->
        Mutex.protect g.m (fun () ->
            g.last_timeouts <- g.last_timeouts + Health.timeouts health;
            g.probes <- { store; run = probe; health } :: g.probes);
        ensure_ticking ()

let used g =
  if not g.used then (
    g.used <- true;
    true)
  else false

(* Called under [g.m]: [None] when the bytes were charged at once. *)
let enter g line b =
  if room g line b then (
    charge g line b;
    None)
  else (
    let w = { bytes = b; wake = Rt.Promise.create () } in
    g.held_back <- true;
    Queue.push w (queue g line);
    arm g;
    Some w)

(* A waiter cancelled while in line leaves it having taken nothing. *)
let await_turn g line w =
  let unregister =
    Stop.on_request (fun () ->
        ignore (Rt.Promise.try_resolve w.wake (Error Stop.Stopping)))
  in
  Fun.protect ~finally:unregister (fun () ->
      match Rt.Promise.await w.wake with
        | Ok () -> ()
        | Error e -> raise e
        | exception e ->
            Mutex.protect g.m (fun () ->
                if not (Rt.Promise.try_resolve w.wake (Error e)) then (
                  match line with
                    | First | Chunk -> Budget.release g.budget w.bytes
                    | Slice -> ());
                let q = queue g line in
                let kept = Queue.create () in
                Queue.iter (fun x -> if x != w then Queue.push x kept) q;
                Queue.clear q;
                Queue.transfer kept q;
                pump g;
                arm g);
            raise e)

let acquire t ~chunk bytes =
  let b = bytes + request_overhead in
  match t with
    | Open -> ticket ~chunk 0
    | Governed g ->
        let line = line_of ~chunk in
        let first, waiter =
          Mutex.protect g.m (fun () ->
              let first = used g in
              (first, enter g line b))
        in
        if first then ensure_ticking ();
        Option.iter (await_turn g line) waiter;
        ticket ~chunk b

let try_acquire t ~chunk bytes =
  let b = bytes + request_overhead in
  match t with
    | Open -> Some (ticket ~chunk 0)
    | Governed g ->
        let line = line_of ~chunk in
        let first, ticket =
          Mutex.protect g.m (fun () ->
              let first = used g in
              if
                room g line b
                && ((not chunk) || Budget.spends g.budget ~now:(Rt.now ()) b)
              then (
                charge g line b;
                (first, Some (ticket ~chunk b)))
              else (
                g.held_back <- true;
                g.drops <- g.drops + 1;
                (first, None)))
        in
        if first then ensure_ticking ();
        ticket

(* Called under [g.m]. *)
let count g ticket bytes =
  let now = Rt.now () in
  let sent = float_of_int bytes in
  g.completed_since <- g.completed_since +. sent;
  Law.completed g.law ~now sent ~elapsed:(now -. ticket.counted_at);
  ticket.uncounted <- ticket.uncounted - bytes;
  ticket.counted_at <- now

(* Asking for a slice says the transport took the one before it. It counts
   then: a chunk can take longer than the law's throughput window to complete,
   and the rate holds while that window is empty. *)
let count_slice g ticket =
  let written = min ticket.slice ticket.uncounted in
  if written > 0 then count g ticket written;
  ticket.slice <- 0

let pace t ticket ~remaining =
  match t with
    | Governed g when ticket.chunk ->
        let waiter, s =
          Mutex.protect g.m (fun () ->
              set_writing g ticket false;
              count_slice g ticket;
              let s = Budget.slice g.budget ~remaining in
              ticket.slice <- s;
              let waiter = enter g Slice s in
              if Option.is_none waiter then set_writing g ticket (s < remaining);
              (waiter, s))
        in
        Option.iter
          (fun w ->
            await_turn g Slice w;
            Mutex.protect g.m (fun () -> set_writing g ticket (s < remaining)))
          waiter;
        s
    | Governed _ | Open -> remaining

let left t ticket ~answered =
  match t with
    | Open -> ()
    | Governed g ->
        Mutex.protect g.m (fun () ->
            Budget.release g.budget ticket.taken;
            set_writing g ticket false;
            if answered then count g ticket ticket.uncounted;
            pump g;
            arm g)

let completed t ticket = left t ticket ~answered:true
let abandoned t ticket = left t ticket ~answered:false

let waiting = function
  | Open -> 0
  | Governed g -> Mutex.protect g.m (fun () -> waiting_in g)

let admitted t (mode : Store.mode) ~chunk bytes f =
  let ticket =
    match mode with
      | Wait -> acquire t ~chunk bytes
      | Best_effort -> (
          match try_acquire t ~chunk bytes with
            | Some ticket -> ticket
            | None -> raise Rt.Cancelled)
  in
  let pace =
    match t with
      | Governed _ when chunk ->
          Some (fun remaining -> pace t ticket ~remaining)
      | Governed _ | Open -> None
  in
  match f pace with
    | v ->
        completed t ticket;
        v
    | exception e ->
        abandoned t ticket;
        raise e

type link_state = [ `Ramping | `Steady | `Backing_off | `Leased ]
type limit = Law.limit = Configured | Measured | Estimating
type process_mode = [ `Owner | `Leased | `Local ]

let enum_codec name cases =
  ( (fun v -> `String (List.assoc v cases)),
    function
    | `String s -> (
        match List.find_opt (fun (_, n) -> n = s) cases with
          | Some (v, _) -> Ok v
          | None -> Error (name ^ ": " ^ s))
    | _ -> Error (name ^ ": not a string") )

let link_state_to_yojson, link_state_of_yojson =
  enum_codec "state"
    [
      (`Ramping, "ramping");
      (`Steady, "steady");
      (`Backing_off, "backingOff");
      (`Leased, "leased");
    ]

let limit_to_yojson, limit_of_yojson = enum_codec "limit" Lease.limits

let process_mode_to_yojson, process_mode_of_yojson =
  enum_codec "mode" [(`Owner, "owner"); (`Leased, "leased"); (`Local, "local")]

type lessee_status = {
  pid : int;
  rate : float; [@key "rateBytesPerSec"]
  in_flight : int; [@key "inFlightBytes"]
  waiting : int;
  held_back : bool; [@key "heldBack"]
  probe_ms : float option; [@key "probeMs"] [@default None]
}
[@@deriving yojson { strict = false }]

type link_status = {
  name : string;
  state : link_state;
  limit : limit;
  max_rate : float option; [@key "maxRateBytesPerSec"] [@default None]
  rate : float; [@key "rateBytesPerSec"]
  capacity : float option; [@key "capacityBytesPerSec"] [@default None]
  achieved : float; [@key "achievedBytesPerSec"]
  base_delay_ms : float option; [@key "baseDelayMs"] [@default None]
  queueing_delay_ms : float; [@key "queueingDelayMs"]
  in_flight : int; [@key "inFlightBytes"]
  window : float; [@key "windowBytes"]
  drops : int;
  headroom : float;
  target_delay_ms : float; [@key "targetDelayMs"]
  waiting : int;
  mode : process_mode;
  own_rate : float option; [@key "ownRateBytesPerSec"] [@default None]
  lessees : lessee_status list; [@default []]
}
[@@deriving yojson { strict = false }]

let ms s = Float.round (s *. 10000.) /. 10.

(* §4.9: links in use, by name. *)
let status () =
  let mode = Mutex.protect proc_m (fun () -> proc.mode) in
  let one g =
    Mutex.protect g.m (fun () ->
        let now = Rt.now () in
        {
          name = g.name;
          state =
            (match (mode, Law.phase g.law) with
              | Leased, _ -> `Leased
              | _, Law.Ramping -> `Ramping
              | _, Steady -> `Steady
              | _, Backing_off -> `Backing_off);
          limit = Law.limit g.law;
          max_rate = g.settings.max_rate;
          rate =
            (if mode = Leased then Budget.rate g.budget else Law.rate g.law);
          capacity = Law.capacity g.law;
          achieved = Law.achieved g.law ~now;
          base_delay_ms = Option.map ms (Law.base_delay g.law);
          queueing_delay_ms = ms (Law.queueing g.law);
          in_flight = Budget.in_flight g.budget;
          window = Budget.window_bytes g.budget;
          drops = g.drops;
          headroom = g.settings.headroom;
          target_delay_ms = ms g.settings.target_delay;
          waiting = waiting_in g;
          mode =
            (match mode with
              | Owner -> `Owner
              | Leased -> `Leased
              | Local -> `Local);
          own_rate = (if mode = Owner then Some g.own_grant else None);
          lessees =
            (if mode <> Owner then []
             else
               List.sort compare
                 (Hashtbl.fold
                    (fun pid (l : lessee) acc ->
                      {
                        pid;
                        rate = l.grant;
                        in_flight = l.report.in_flight;
                        waiting = l.report.waiting;
                        held_back = l.report.held_back;
                        probe_ms =
                          (match l.report.probes with
                            | [] -> None
                            | ps ->
                                Some
                                  (ms
                                     (List.fold_left
                                        (fun a (_, d) -> Float.min a d)
                                        infinity ps)));
                      }
                      :: acc)
                    g.lessees []));
        })
  in
  List.filter_map
    (fun g ->
      if Mutex.protect g.m (fun () -> dormant g) then None else Some (one g))
    (List.sort (fun (a : gate) b -> compare a.name b.name) (governed ()))
