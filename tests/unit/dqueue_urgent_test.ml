(* Urgent ids and yielding (spec durable-queue §4.1, §4.6): what runs ahead of
   a backlog, also after a restart, and what becomes of the job it overtakes. *)

open Tsync_core

let p fmt = Printf.printf (fmt ^^ "\n")

let kind =
  {
    Dqueue.decode = (fun b -> Some b);
    encode = Fun.id;
    key = (fun _ -> None);
    note = (fun b _ -> b ^ "!");
    accepts = (fun _ -> true);
    undecodable = `Discard;
  }

let dir =
  Filename.concat
    (Filename.get_temp_dir_name ())
    (Printf.sprintf "tsync-dq-urgent-%d" (Unix.getpid ()))

let until what cond =
  let rec go n =
    if n = 0 then failwith ("never happened: " ^ what)
    else if not (cond ()) then (
      Rt.sleep 0.01;
      go (n - 1))
  in
  go 1000

let () =
  Fs.rm_rf dir;
  Rt.run_sync (fun () ->
      let ran = ref [] in
      let said () = String.concat " " (List.rev !ran) in
      let records = Dqueue.Records.open_ (Filename.concat dir "log") in
      let queue () = Dqueue.create ~name:"log" ~ordered:true kind records in
      let first = Dqueue.urgent_id `First
      and second = Dqueue.urgent_id `Second in
      let q = queue () in
      List.iter (fun j -> ignore (Dqueue.post q j)) ["a"; "b"];
      ignore (Dqueue.post ~mint:second q "folder1");
      ignore (Dqueue.post ~mint:first q "file1");
      ignore (Dqueue.post ~mint:second q "folder2");
      ignore (Dqueue.post ~mint:first q "file2");
      ignore (Dqueue.post q "c");
      (* Never started: the records alone say the order to the next owner. *)
      let q = queue () in
      Dqueue.start q (fun _ j ~cancel:_ -> ran := j :: !ran);
      until "drained" (fun () -> Dqueue.idle q);
      p "a backlog of a b, then urgent records, then c: %s" (said ());
      ran := [];
      let records = Dqueue.Records.open_ (Filename.concat dir "yield") in
      let q = Dqueue.create ~name:"yield" ~ordered:true kind records in
      let steps = ref 0 in
      Dqueue.start q (fun id j ~cancel:_ ->
          ran := ("+" ^ j) :: !ran;
          if j = "long" then
            while !steps < 100 do
              if Dqueue.overtaken q id then raise Dqueue.Yield;
              incr steps;
              Rt.sleep 0.01
            done;
          ran := ("-" ^ j) :: !ran);
      ignore (Dqueue.post q "long");
      ignore (Dqueue.post q "next");
      until "the long job started" (fun () -> !steps > 2);
      ignore (Dqueue.post ~mint:first q "urgent");
      until "drained" (fun () -> Dqueue.idle q);
      p "a long job overtaken: %s" (said ());
      p "failures noted: %d; records left: %d"
        (List.length (Dqueue.retrying q) + List.length (Dqueue.parked q))
        (List.length (Dqueue.Records.list records));
      ran := [];
      let records = Dqueue.Records.open_ (Filename.concat dir "parked") in
      let q = Dqueue.create ~name:"parked" ~ordered:true kind records in
      let release = Atomic.make false in
      Dqueue.start q (fun id j ~cancel:_ ->
          ran := j :: !ran;
          if String.starts_with ~prefix:"bad" j then
            Fail.raise_ Fail.Refused "never";
          if j = "long" then
            while not (Atomic.get release) do
              if Dqueue.overtaken q id then raise Dqueue.Yield;
              Rt.sleep 0.01
            done);
      ignore (Dqueue.post q "bad");
      ignore (Dqueue.post ~mint:first q "bad-urgent");
      until "parked" (fun () -> List.length (Dqueue.parked q) = 2);
      ignore (Dqueue.post q "long");
      until "the long job started" (fun () -> List.mem "long" !ran);
      p "re-armed: %d" (Dqueue.rearm q);
      Rt.sleep 0.1;
      Atomic.set release true;
      until "parked again" (fun () ->
          List.length (Dqueue.parked q) = 2 && Dqueue.pending q = 0);
      p "the long job ran %d time(s)"
        (List.length (List.filter (( = ) "long") !ran)));
  Test_support.finish dir
