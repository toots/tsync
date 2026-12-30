(* A radio that naps between probes delays one answer; a queue delays all. *)

open Tsync_core
open Tsync_store

let p fmt = Printf.printf (fmt ^^ "\n%!")
let target_delay = 0.05

let settings =
  {
    Uplink.enabled = true;
    law =
      { headroom = 0.8; target_delay; min_rate = 64. *. 1024.; max_rate = None };
  }

let queueing name =
  (List.find (fun (l : Uplink.link_status) -> l.name = name) (Uplink.status ()))
    .queueing_delay_ms

(* The first round of probes is fast, so each path learns its baseline. *)
let probed name ~slow =
  let link = Uplink.link name settings in
  let last = ref (Rt.now ()) and rounds = ref 0 and slowed = ref 0 in
  let probe () =
    let after_a_pause = Rt.now () -. !last > 1. in
    if after_a_pause then incr rounds;
    let delayed = !rounds > 1 && slow ~after_a_pause in
    if delayed then incr slowed;
    Rt.sleep (if delayed then 0.15 else 0.01);
    last := Rt.now ();
    None
  in
  Uplink.attach link ~store:name ~probe ~health:(Health.create name);
  (link, Uplink.acquire link ~chunk:true (1024 * 1024), slowed)

let () =
  Rt.run_sync (fun () ->
      let nap, nap_ticket, napped =
        probed "nap" ~slow:(fun ~after_a_pause -> after_a_pause)
      in
      let queue, queue_ticket, queued =
        probed "queue" ~slow:(fun ~after_a_pause:_ -> true)
      in
      let deadline = Rt.now () +. 20. in
      while (!napped < 4 || !queued < 4) && Rt.now () < deadline do
        Rt.sleep 0.1
      done;
      Rt.sleep 0.5;
      let over name = queueing name > target_delay *. 1000. in
      p "naps met: %b, read as a queue: %b" (!napped >= 4) (over "nap");
      p "queues met: %b, read as a queue: %b" (!queued >= 4) (over "queue");
      Uplink.abandoned nap nap_ticket;
      Uplink.abandoned queue queue_ticket)
