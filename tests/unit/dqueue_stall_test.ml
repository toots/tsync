(* A stalled queue (spec durable-queue §8): what is reported as one, and what
   only looks like one. *)

open Tsync_core

let p fmt = Printf.printf (fmt ^^ "\n")
let stall_warning = 0.6

let kind =
  {
    Dqueue.decode = (fun b -> Some b);
    encode = Fun.id;
    key = (fun b -> Some b);
    note = (fun b _ -> b);
    accepts = (fun _ -> true);
    undecodable = `Discard;
  }

let dir =
  Filename.concat
    (Filename.get_temp_dir_name ())
    (Printf.sprintf "tsync-dq-stall-%d" (Unix.getpid ()))

let until what cond =
  let rec go n =
    if n = 0 then failwith ("never happened: " ^ what)
    else if not (cond ()) then (
      Rt.sleep 0.01;
      go (n - 1))
  in
  go 1000

(* Whether the queue was seen stalled over three warning delays. *)
let watched ?(meanwhile = ignore) q =
  let ends = Rt.now () +. (3. *. stall_warning) in
  let rec go seen =
    if Rt.now () >= ends then seen
    else (
      meanwhile ();
      Rt.sleep 0.05;
      go (seen || Dqueue.stalled q <> None))
  in
  go false

let () =
  Fs.rm_rf dir;
  let warnings = Atomic.make 0 in
  Atomic.set Log.sink (fun level _ ->
      if level = Log.Warn then Atomic.incr warnings);
  Rt.run_sync (fun () ->
      let case ?(ordered = false) ?(paused = false) ?(kind = kind) ?meanwhile
          name run =
        Atomic.set warnings 0;
        let release = Rt.Promise.create () in
        let q =
          Dqueue.create ~stall_warning ~name ~ordered kind
            (Dqueue.Records.open_ (Filename.concat dir name))
        in
        Dqueue.start ~paused q (fun _ _ ~cancel:_ -> run release);
        ignore (Dqueue.post q "job");
        let seen =
          watched ?meanwhile:(Option.map (fun f () -> f q) meanwhile) q
        in
        p "%s: stalled %b, warnings %d" name seen (Atomic.get warnings);
        (q, release)
      in
      let ends (q, release) =
        Rt.Promise.resolve release ();
        until "the job ends" (fun () -> Dqueue.idle q);
        p "  once it ended: stalled %b" (Dqueue.stalled q <> None);
        q
      in
      let q = ends (case "a stuck job" Rt.Promise.await) in
      Rt.sleep (1.5 *. stall_warning);
      ignore (Dqueue.post q "again");
      p "  a job posted long after: stalled %b" (Dqueue.stalled q <> None);
      ignore
        (ends
           (case ~ordered:true "a stuck job of an ordered queue"
              Rt.Promise.await));
      ignore
        (ends
           (case "a job that advances" ~meanwhile:Dqueue.progressed
              Rt.Promise.await));
      ignore
        (ends
           (case "a job whose bytes are being sent"
              ~meanwhile:(fun _ -> Dqueue.sent_bytes ())
              Rt.Promise.await));
      ignore
        (case "a job that fails and waits" (fun _ ->
             raise
               (Fail.E
                  (Fail.make Fail.Load ~retry_after:60. "asked to come back"))));
      let unread = Rt.Promise.create () in
      let decode b =
        Rt.Promise.await unread;
        Some b
      in
      let stuck =
        case ~ordered:true ~kind:{ kind with decode }
          "an ordered queue stuck reading its next job" Rt.Promise.await
      in
      Rt.Promise.resolve unread ();
      ignore (ends stuck);
      ignore
        (case ~ordered:true "an ordered job that fails and waits" (fun _ ->
             raise
               (Fail.E
                  (Fail.make Fail.Load ~retry_after:60. "asked to come back"))));
      ignore (case ~paused:true "a paused queue" Rt.Promise.await));
  Test_support.finish dir
