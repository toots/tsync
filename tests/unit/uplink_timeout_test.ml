(* A stall's timeout is read once the retries have counted a few slices, in a
   throughput window that is otherwise empty. *)

module L = Tsync_store.Uplink_law

let p fmt = Printf.printf (fmt ^^ "\n%!")
let mib = 1024. *. 1024.

let settings =
  {
    L.headroom = 0.8;
    target_delay = 0.05;
    min_rate = 64. *. 1024.;
    max_rate = None;
  }

let tick law ~now ~delay =
  L.observe_delay law (`Round_trip "store") delay;
  L.tick law ~now ~limited:true ~blocked:false ~busy:true

(* Sends at the law's rate until a queue ends the ramp. *)
let rec measured law ~now =
  if L.capacity law <> None then now
  else (
    let now = now +. L.tick_interval in
    L.completed law ~now
      (L.rate law *. L.tick_interval)
      ~elapsed:L.tick_interval;
    tick law ~now ~delay:(if L.rate law >= 4. *. mib then 0.3 else 0.01);
    measured law ~now)

let stalled law ~now =
  let now = now +. 60. in
  L.completed law ~now (0.5 *. mib) ~elapsed:1.;
  L.timed_out law ~now;
  now

let () =
  let law = L.create settings ~now:0. in
  let now = measured law ~now:0. in
  let capacity = Option.get (L.capacity law) and rate = L.rate law in
  let now = stalled law ~now in
  tick law ~now ~delay:0.01;
  p "known capacity: kept within %.2f, rate cut to %.2f"
    (Option.get (L.capacity law) /. capacity)
    (L.rate law /. rate);
  let law = L.create settings ~now:0. in
  ignore (stalled law ~now:0.);
  p "unknown capacity stays unknown: %b" (L.capacity law = None)
