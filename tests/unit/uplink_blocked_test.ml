(* Two senders the governor never holds back meet the same queue: one waits for
   the transport, the other has little to send. *)

open Tsync_core
open Tsync_store

let p fmt = Printf.printf (fmt ^^ "\n%!")
let kib = 1024

let settings =
  {
    Uplink.enabled = true;
    law =
      {
        headroom = 0.8;
        target_delay = 0.05;
        min_rate = 64. *. 1024.;
        max_rate = None;
      };
  }

let status name =
  List.find (fun (l : Uplink.link_status) -> l.name = name) (Uplink.status ())

(* The first probes are fast, so the path learns its baseline. *)
let link name =
  let link = Uplink.link name settings in
  let probes = ref 0 in
  let probe () =
    incr probes;
    Rt.sleep (if !probes > 2 then 0.2 else 0.01);
    None
  in
  Uplink.attach link ~store:name ~probe ~health:(Health.create name);
  link

let send link bytes ~each_slice ~answer =
  Uplink.admitted link Wait ~chunk:true bytes (fun pace ->
      let pace = Option.get pace in
      let rec go remaining =
        if remaining > 0 then (
          let slice = pace remaining in
          each_slice ();
          go (remaining - slice))
      in
      go bytes;
      answer ())

let queued name = (status name).queueing_delay_ms > 50.

let () =
  Rt.run_sync (fun () ->
      let blocked = link "blocked" and sparse = link "sparse" in
      let deadline = Rt.now () +. 20. in
      let running () = Rt.now () < deadline in
      let ended = ref false and grew = ref false in
      let start = (status "blocked").rate in
      let watch () =
        while running () && not !ended do
          Rt.sleep 0.1;
          let s = status "blocked" in
          if s.rate > start then grew := true;
          if s.capacity <> None then ended := true
        done
      in
      Rt.iter_concurrently
        (fun f -> f ())
        [
          (fun () ->
            while running () && not !ended do
              send blocked (512 * kib)
                ~each_slice:(fun () -> Rt.sleep 0.04)
                ~answer:ignore
            done);
          (fun () ->
            while running () do
              send sparse (64 * kib) ~each_slice:ignore ~answer:(fun () ->
                  Rt.sleep 0.9)
            done);
          watch;
        ];
      p "blocked by the transport: ramp ended %b, rate grew %b" !ended !grew;
      p "little to send: queue seen %b, capacity unknown %b" (queued "sparse")
        ((status "sparse").capacity = None))
