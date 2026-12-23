(* Time the process did not run is no stall (spec durable-queue §8). The process
   is stopped, as its clock keeps running then like on a sleeping machine. *)

open Tsync_core

let p fmt = Printf.printf (fmt ^^ "\n%!")
let stall_warning = 1.

let kind =
  {
    Dqueue.decode = (fun b -> Some b);
    encode = Fun.id;
    key = (fun b -> Some b);
    note = (fun b _ -> b);
    accepts = (fun _ -> true);
    undecodable = `Discard;
  }

let () =
  let dir = Filename.temp_dir "tsync-dq-sleep" "" in
  Rt.run_sync (fun () ->
      let release = Rt.Promise.create () in
      let q =
        Dqueue.create ~stall_warning ~name:"asleep" ~ordered:false kind
          (Dqueue.Records.open_ dir)
      in
      Dqueue.start q (fun _ _ ~cancel:_ -> Rt.Promise.await release);
      ignore (Dqueue.post q "job");
      Rt.sleep 0.3;
      let waker =
        Unix.create_process "/bin/sh"
          [|
            "sh"; "-c"; Printf.sprintf "sleep 3; kill -CONT %d" (Unix.getpid ());
          |]
          Unix.stdin Unix.stdout Unix.stderr
      in
      let before = Rt.now () in
      Unix.kill (Unix.getpid ()) Sys.sigstop;
      (* The signal may land a moment after the call returns. *)
      let rec until_stopped last tries =
        if tries = 0 then failwith "the process was never stopped";
        Rt.sleep 0.01;
        let now = Rt.now () in
        if now -. last < 2. then until_stopped now (tries - 1)
      in
      until_stopped before 300;
      let rec watch ends seen =
        if Rt.now () >= ends then seen
        else (
          let seen = seen || Dqueue.stalled q <> None in
          Rt.sleep 0.02;
          watch ends seen)
      in
      p "stalled on waking: %b"
        (watch (Rt.now () +. (stall_warning /. 2.)) false);
      p "stalled once it stays stuck: %b"
        (watch (Rt.now () +. (3. *. stall_warning)) false);
      Rt.Promise.resolve release ();
      ignore (Unix.waitpid [] waker));
  Fs.rm_rf dir
