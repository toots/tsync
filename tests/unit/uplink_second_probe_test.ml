(* A second probe that fails or hangs leaves the first one's answer. *)

open Tsync_core
open Tsync_store

let p fmt = Printf.printf (fmt ^^ "\n%!")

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

let base_delay name =
  (List.find (fun (l : Uplink.link_status) -> l.name = name) (Uplink.status ()))
    .base_delay_ms

let probed name ~second =
  let link = Uplink.link name settings in
  let probes = ref 0 in
  let probe () =
    incr probes;
    if !probes mod 2 = 0 then second () else Rt.sleep 0.01;
    None
  in
  Uplink.attach link ~store:name ~probe ~health:(Health.create name);
  (link, Uplink.acquire link ~chunk:true (1024 * 1024))

let () =
  Rt.run_sync (fun () ->
      let failing, failing_ticket =
        probed "failing" ~second:(fun () -> failwith "connection lost")
      in
      let hanging, hanging_ticket =
        probed "hanging" ~second:(fun () -> Rt.sleep 3600.)
      in
      let deadline = Rt.now () +. 30. in
      while
        (base_delay "failing" = None || base_delay "hanging" = None)
        && Rt.now () < deadline
      do
        Rt.sleep 0.1
      done;
      let first_kept name =
        match base_delay name with Some ms -> ms < 1000. | None -> false
      in
      p "second probe fails, first answer kept: %b" (first_kept "failing");
      p "second probe hangs, first answer kept: %b" (first_kept "hanging");
      Uplink.abandoned failing failing_ticket;
      Uplink.abandoned hanging hanging_ticket)
