(* 07 §5.5 [totals]: a report never waits for a count, serves the last one
   while another runs, and keeps it when that one fails. *)

open Tsync_core
open Tsync_store
open Tsync_owner

let p fmt = Printf.printf (fmt ^^ "\n%!")
let d = Domain_name.v "d"
let root = Printf.sprintf "/tmp/tsync-totals-%d" (Unix.getpid ())

let folder name =
  Bigstring.of_string
    (Folder.marker_body { name; id = Folder_id.v "0123456789ab-1" })

let shown (t : Tsync_status.Status_report.totals) =
  let n = Option.fold ~none:"-" ~some:string_of_int in
  Printf.sprintf
    "%s: refreshing %b, chunks %s, bytes %s, manifests %s, sampled %b, error %s"
    (if t.exact then "exact" else "estimate")
    t.refreshing (n t.chunks) (n t.bytes) (n t.manifests) (t.sampled_ago <> None)
    (Option.value ~default:"-" t.error)

let () =
  Fs.rm_rf root;
  let disk = Local.create ~name:"main" root in
  let gate = Rt.Semaphore.create 1 and refuse = Atomic.make false in
  let listings = Atomic.make 0 in
  let store =
    {
      disk with
      list_prefix =
        (fun ?max_keys prefix ->
          Atomic.incr listings;
          Rt.Semaphore.with_slot gate (fun () ->
              if Atomic.get refuse then
                Fail.raise_ Fail.Refused "listing is denied";
              disk.list_prefix ?max_keys prefix));
    }
  in
  Rt.run_sync (fun () ->
      (* Two chunks in a shard the estimate reads, one in a shard it skips. *)
      List.iter
        (fun name ->
          let shard = String.sub name 0 3 in
          disk.put
            (Key.v (Printf.sprintf "tsync/d/chunks/%s/%s" shard name))
            (Bigstring.of_string "12345"))
        [
          "0400000000000000-0000000000000001";
          "0400000000000000-0000000000000002";
          "0410000000000000-0000000000000003";
        ];
      List.iter
        (fun leaf -> disk.put (Key.child d Folder_id.root leaf) (folder leaf))
        ["a"; "b"];
      let ask ?(reload = false) t ~exact =
        Totals.ask t store d ~exact ~reload
      in
      let rec settled t ~exact tries =
        let r = ask t ~exact in
        if r.refreshing && tries > 0 then (
          Rt.sleep 0.02;
          settled t ~exact (tries - 1))
        else r
      in
      let held f = Rt.Semaphore.with_slot gate f in
      let estimate = Totals.create () and full = Totals.create () in
      held (fun () -> p "first asked    %s" (shown (ask estimate ~exact:false)));
      p "a small store  %s" (shown (settled estimate ~exact:false 500));
      p "every shard    %s"
        (ignore (ask full ~exact:true);
         shown (settled full ~exact:true 500));
      let before = Atomic.get listings in
      ignore (ask full ~exact:true);
      Rt.sleep 0.1;
      p "asked again, listings made: %d" (Atomic.get listings - before);
      disk.put (Key.child d Folder_id.root "c") (folder "c");
      held (fun () ->
          p "reload         %s" (shown (ask full ~exact:true ~reload:true)));
      p "recounted      %s" (shown (settled full ~exact:true 500));
      Atomic.set refuse true;
      ignore (ask full ~exact:true ~reload:true);
      p "a failed count %s" (shown (settled full ~exact:true 500));
      Atomic.set refuse false;
      (* Answered by the double: 2 chunks in each shard, 8192 in all. *)
      let entry shard n : Store.entry =
        let name = Printf.sprintf "%s0000000000000-%016x" shard n in
        {
          key = Key.v (Printf.sprintf "tsync/d/chunks/%s/%s" shard name);
          size = 5;
          last_modified = 0.;
          etag = None;
          checksum = None;
        }
      in
      let whole_listings = Atomic.make 0 in
      let large =
        {
          store with
          list_prefix =
            (fun ?max_keys prefix ->
              match
                ( max_keys,
                  String.split_on_char '/' (Key.prefix_to_string prefix) )
              with
                | Some n, _ ->
                    Atomic.incr whole_listings;
                    List.init n (entry "000")
                | None, [_; _; "chunks"; shard; _] ->
                    [entry shard 1; entry shard 2]
                | None, _ -> []);
        }
      in
      let sampled = Totals.create () in
      let ask () = Totals.ask sampled large d ~exact:false ~reload:false in
      ignore (ask ());
      let rec wait tries =
        let r = ask () in
        if r.refreshing && tries > 0 then (
          Rt.sleep 0.02;
          wait (tries - 1))
        else r
      in
      p "a large store  %s" (shown (wait 500));
      p "its whole chunk area was listed %d times" (Atomic.get whole_listings));
  Fs.rm_rf root
