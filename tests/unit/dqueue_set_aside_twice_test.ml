(* Two readers of one log meet the same undecodable record (spec durable-queue
   R6): the one that comes second finds it gone and sets nothing aside. *)

open Tsync_core

let p fmt = Printf.printf (fmt ^^ "\n")

let dir =
  Filename.concat
    (Filename.get_temp_dir_name ())
    (Printf.sprintf "tsync-dq-twice-%d" (Unix.getpid ()))

let () =
  Fs.rm_rf dir;
  let records = Dqueue.Records.open_ dir in
  let id = Dqueue.Records.create records "garbage" in
  let set_aside () =
    match Dqueue.Records.set_aside records id with
      | () -> "done"
      | exception e -> "raised " ^ Printexc.to_string e
  in
  p "first reader: %s" (set_aside ());
  p "second reader: %s" (set_aside ());
  p "set aside: %d, records left: %d"
    (List.length (Dqueue.Records.set_aside_records records))
    (List.length (Dqueue.Records.list records));
  Fs.rm_rf dir
