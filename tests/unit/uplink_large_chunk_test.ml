open Tsync_core
open Tsync_store

let p fmt = Printf.printf (fmt ^^ "\n%!")
let mib = 1024 * 1024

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

(* No probe is attached, so nothing reads as a queue. *)
let () =
  Rt.run_sync (fun () ->
      let link = Uplink.link "large" settings in
      let chunk = 1024 * mib in
      let ticket = Uplink.acquire link ~chunk:true chunk in
      let start = (status "large").rate in
      let deadline = Rt.now () +. 15. in
      let rec write remaining =
        let grown = (status "large").rate >= 2. *. start in
        if grown || Rt.now () > deadline then (grown, remaining)
        else write (remaining - Uplink.pace link ticket ~remaining)
      in
      let grown, remaining = write chunk in
      p "the chunk is still being written: %b"
        (0 < remaining && remaining < chunk);
      p "its slices count as throughput: %b" ((status "large").achieved > 0.);
      p "the rate grows before it completes: %b" grown;
      Uplink.abandoned link ticket)
