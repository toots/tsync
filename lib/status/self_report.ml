open Tsync_core

type rate = {
  m : Mutex.t;
  mutable at : float;
  mutable value : float;
  mutable last : float option;
}

let rate ~now = { m = Mutex.create (); at = now; value = 0.; last = None }

let per_second r ~now v =
  Mutex.protect r.m (fun () ->
      match r.last with
        | Some x when now -. r.at < 1. -> x
        | _ ->
            let x = (v -. r.value) /. Float.max 0.001 (now -. r.at) in
            r.at <- now;
            r.value <- v;
            r.last <- Some x;
            x)

let started_at = Unix.gettimeofday ()
let cpu = rate ~now:started_at

(* A figure of the report, never a reason to fail it. Android denies an app
   this file and logs each attempt (pitfall B-8.11), so a refusal is final. *)
let load_avg_denied = Atomic.make false

let load_avg () =
  if Atomic.get load_avg_denied then None
  else (
    match Fs.read_file_opt "/proc/loadavg" with
      | exception _ ->
          Atomic.set load_avg_denied true;
          None
      | None -> None
      | Some s -> (
          match String.split_on_char ' ' s with
            | one :: _ -> float_of_string_opt one
            | [] -> None))

(* Pools that share a name (one per domain or host) are one row. *)
let pools () =
  let add rows s =
    let name, held, waiting, width = Rt.Semaphore.stats s in
    let same (p : Status_report.pool) = p.name = name in
    match List.partition same rows with
      | [p], rest ->
          {
            p with
            in_flight = p.in_flight + held;
            waiting = p.waiting + waiting;
            max = p.max + width;
          }
          :: rest
      | _ -> { name; in_flight = held; waiting; max = width } :: rows
  in
  List.sort compare (List.fold_left add [] (Rt.Semaphore.named ()))

let self ?traffic ?listener ~role ~serves () : Status_report.self =
  let now = Unix.gettimeofday () in
  let u = Usage.sample () in
  {
    server =
      {
        hostname = Unix.gethostname ();
        pid = Pid.self ();
        started_at;
        uptime = now -. started_at;
        load_avg = load_avg ();
        role;
        serves;
      };
    usage =
      {
        cpu_seconds = u.cpu_seconds;
        cpu_percent = 100. *. per_second cpu ~now u.cpu_seconds;
        cpu_percent_avg =
          100. *. u.cpu_seconds /. Float.max 0.001 (now -. started_at);
        rss_bytes = u.resident;
        private_bytes = u.private_;
        swapped_bytes = u.swapped;
        anonymous_bytes = u.anonymous;
        file_backed_bytes = u.file_backed;
        heap_bytes = u.heap;
        top_heap_bytes = u.top_heap;
        stacks_bytes = Some u.stacks;
        minor_collections = u.minor_collections;
        major_collections = u.major_collections;
      };
    uplinks = Tsync_store.Uplink.status ();
    traffic;
    recent_errors =
      List.map
        (fun (t, level, message) -> { Status_report.t; level; message })
        (Log.recent ());
    listener;
    pools = pools ();
  }
