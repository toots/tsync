(* A copy job that asks a slow main about many keys is no stall (spec
   durable-queue §8), though it copies nothing. *)

open Tsync_core
open Tsync_store

let p fmt = Printf.printf (fmt ^^ "\n%!")
let d = Domain_name.v "d"
let stall_warning = 0.6
let asked = 30
let delay = 0.06
let folder = Folder_id.v "0000000000a1-1"

let () =
  Atomic.set Log.sink (fun _ _ -> ());
  let root = Filename.temp_dir "tsync-copy-stall" "" in
  let case name owe =
    let local n =
      Local.create ~name:n
        (Filename.concat root
           (Text.replace_all ~sub:" " ~by:"-" name ^ "-" ^ n))
    in
    let main = local "main" and copy = local "copy" in
    let answers = Atomic.make 0 in
    let slowly f k =
      Rt.sleep delay;
      Atomic.incr answers;
      f k
    in
    let slow =
      {
        main with
        head_opt = slowly main.head_opt;
        get_opt = slowly main.get_opt;
      }
    in
    let c =
      Composite.create ~domain:d
        ~timing:{ Composite.default_timing with stall_warning }
        ~data_dir:(Filename.concat root (name ^ "-data"))
        ~owner:true ~poke:ignore
        ~knowledge:{ is_index = (fun _ -> false); is_log = (fun _ -> false) }
        [
          { name = "main"; role = Main; store = slow };
          { name = "copy"; role = Replica; store = copy };
        ]
    in
    owe c ~main ~copy;
    Atomic.set answers 0;
    Composite.start c;
    let rec watch seen tries =
      let s = List.hd (Composite.copy_stats c) in
      let seen = seen || s.stalled <> None in
      if s.owed = 0 then Printf.sprintf "stalled %b" seen
      else if tries = 0 then "never ended"
      else (
        Rt.sleep 0.02;
        watch seen (tries - 1))
    in
    let outcome = watch false 1500 in
    p "%s: the main answered %d keys or more %b, %s" name asked
      (Atomic.get answers >= asked)
      outcome
  in
  let keys =
    List.init asked (fun i -> Key.child d folder (Printf.sprintf "f%02d" i))
  in
  let manifest k =
    (Manifest.make ~name:(Key.leaf k) ~size:0
       ~times:{ Fs.mtime = 0; created = 0 }
       ~chunk_size:Chunking.chunk_size_min [])
      .body
  in
  let copy_of c =
    List.find
      (fun (m : Composite.member) -> m.name = "copy")
      (Composite.members c)
  in
  Rt.run_sync (fun () ->
      case "a bulk delete" (fun c ~main:_ ~copy:_ ->
          (Composite.store c).delete_multi keys);
      case "a collection's deletions" (fun c ~main:_ ~copy:_ ->
          Composite.submit_collection_delete c (copy_of c) ~keys ~run:"r"
            ~shard:"000" ~generation:1);
      case "a shared folder the copy holds" (fun c ~main ~copy ->
          let anchor =
            Folder.anchor_body { parent = Folder_id.root; aname = "docs" }
          in
          List.iter
            (fun (s : Store.t) ->
              s.put (Key.anchor d folder) (Bigstring.of_string anchor);
              List.iter
                (fun k -> s.put k (Bigstring.of_string (manifest k)))
                keys)
            [main; copy];
          (* A job owed under the folder makes the copy behind, so the share gets
             one. *)
          ignore ((Composite.store c).delete (Key.child d folder "gone"));
          let token = String.make 32 'a' in
          Composite.put_share c (copy_of c) ~token
            (Printf.sprintf
               {|{"v":1,"domain":"d","expires":9999999999,"type":"dir","folderId":"%s","filename":"f"}|}
               (Folder_id.to_string folder))
            (fun body ->
              copy.put (Option.get (Key.share token)) (Bigstring.of_string body))));
  Test_support.finish root
