(* An undecodable record of a queue whose kind discards (spec durable-queue R6):
   logged with its bytes, released, and the records around it still run. *)

open Tsync_core

let p fmt = Printf.printf (fmt ^^ "\n")

let kind =
  {
    Dqueue.decode = (fun b -> if b = "garbage" then None else Some b);
    encode = Fun.id;
    key = (fun _ -> None);
    note = (fun b _ -> b);
    accepts = (fun _ -> true);
    undecodable = `Discard;
  }

let dir =
  Filename.concat
    (Filename.get_temp_dir_name ())
    (Printf.sprintf "tsync-dq-discard-%d" (Unix.getpid ()))

let () =
  Fs.rm_rf dir;
  let warned = ref [] in
  Atomic.set Log.sink (fun level line ->
      if level = Log.Warn then warned := line :: !warned);
  Rt.run_sync (fun () ->
      let records = Dqueue.Records.open_ dir in
      let bad = Dqueue.Records.create records "garbage" in
      ignore (Dqueue.Records.create records "good");
      let ran = ref [] in
      let q = Dqueue.create ~name:"log" ~ordered:true kind records in
      Dqueue.start q (fun _ j ~cancel:_ -> ran := j :: !ran);
      Dqueue.settle q;
      p "ran: %s" (String.concat " " !ran);
      p "records left: %d, set aside: %d"
        (List.length (Dqueue.Records.list records))
        (List.length (Dqueue.Records.set_aside_records records));
      p "the bad record is gone: %b" (Dqueue.Records.read records bad = `Gone);
      p "warnings naming the record with its bytes: %d"
        (List.length
           (List.filter
              (fun line ->
                Text.contains line bad && Text.contains line {|"garbage"|})
              !warned)));
  Test_support.finish dir
