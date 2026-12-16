(* Expiry (spec algorithms/gc.md §4, publication §4.9): what it deletes on a
   local main, first as a dry run, then applied. *)

open Tsync_core
open Tsync_store
open Tsync_gc

let p fmt = Printf.printf fmt
let d = Domain_name.v "d"
let day = 86400.

let () =
  let root =
    Filename.concat
      (Filename.get_temp_dir_name ())
      (Printf.sprintf "tsync-retention-%d" (Unix.getpid ()))
  in
  Fs.rm_rf root;
  let store_root = Filename.concat root "store" in
  let main = Local.create ~name:"main" store_root
  and replica = Local.create ~name:"replica" (Filename.concat root "replica") in
  let now = Unix.gettimeofday () in
  let cutoff = now -. (10. *. day) in
  let ids = [("live", "0000000000a1-1")] in
  let id n = Folder_id.v (List.assoc n ids) in
  let labels = Hashtbl.create 8 in
  let alias s =
    match Hashtbl.find_opt labels s with
      | Some l -> l
      | None ->
          List.fold_left
            (fun s (n, i) -> Text.replace_all ~sub:i ~by:("<" ^ n ^ ">") s)
            s ids
          |> Text.replace_all ~sub:"tsync/d/" ~by:""
  in
  let put ?(age = 0.) key body =
    main.put key (Bigstring.of_string body);
    let t = now -. (age *. day) in
    Unix.utimes (Filename.concat store_root (Key.to_string key)) t t
  in
  let marker parent name child =
    put (Key.child d parent name) (Folder.marker_body { name; id = id child });
    put (Key.anchor d (id child)) (Folder.anchor_body { parent; aname = name })
  in
  let empty name =
    (Manifest.make ~name ~size:0
       ~times:{ Tsync_core.Fs.mtime = 0; created = 0 }
       ~chunk_size:Chunking.chunk_size_min
       [Chunk_key.of_body ""])
      .body
  in
  let file parent name = put (Key.child d parent name) (empty name) in
  Rt.run_sync (fun () ->
      main.put (Key.chunk d (Chunk_key.of_body "")) Bigstring.empty;
      marker Folder_id.root "live" "live";
      file (id "live") "keep.txt";
      List.iter
        (fun (folder, name, days) ->
          let key =
            Key.version d
              ~group:(folder ^ "/" ^ Xxh.dual name)
              ~ns:(Int64.of_float ((now -. (days *. day)) *. 1e9))
          in
          Hashtbl.replace labels (Key.to_string key)
            (Printf.sprintf "version of %.0f days ago in %s/%s" days folder name);
          put key (empty name))
        [
          ("0000000000a1-1", "h", 40.);
          ("0000000000a1-1", "h", 5.);
          ("0000000000a1-1", "old.txt", 30.);
          ("0000000000a1-1", "old.txt", 20.);
          ("0000000000a7-1", "gone", 50.);
        ];
      let folder n = Folder_id.mint ~uuid:"eeeeeeeeeeee" ~counter:n in
      List.iter
        (fun (n, days) ->
          let key = Key.log_entry d n in
          Hashtbl.replace labels (Key.to_string key)
            (Printf.sprintf "log entry %d, of %.0f days ago" n days);
          put ~age:days key
            (Log_entry.encode
               {
                 author = "a";
                 projector = None;
                 commands =
                   [
                     `Folder
                       ( folder n,
                         None,
                         Some
                           {
                             parent = Folder_id.root;
                             name = Printf.sprintf "e%d" n;
                           } );
                   ];
               }))
        [(1, 60.); (2, 45.); (3, 20.); (4, 50.); (5, 40.); (6, 1.)];
      put (Key.tree_head d) {|{"n":4}|};
      put (Key.takeover d 2 ~generation:1) "a";
      put (Key.void d 3) "a";
      put (Key.takeover d 5 ~generation:1) "a";
      put (Key.cursor d) (Key.entry_number 6);
      let share token body = put (Option.get (Key.share token)) body in
      share "aa01"
        (Printf.sprintf {|{"v":1,"expires":%.0f,"domain":"d","type":"file"}|}
           (now -. day));
      put ~age:1. (Option.get (Key.share_download d "aa01")) "zip";
      put ~age:30.
        (Key.v
           (Key.prefix_to_string (Key.share_cache_of (Domain_name.v "e"))
           ^ "aa03.data"))
        "zip";
      share "aa02"
        (Printf.sprintf {|{"v":1,"expires":%.0f,"domain":"d","type":"file"}|}
           (now +. day));
      share "aa03"
        (Printf.sprintf {|{"v":1,"expires":%.0f,"domain":"e","type":"file"}|}
           (now -. day));
      share "aa04" "garbage";
      replica.put
        (Option.get (Key.share "aa05"))
        (Bigstring.of_string
           (Printf.sprintf {|{"v":1,"expires":%.0f,"domain":"d","type":"file"}|}
              (now -. day)));
      put ~age:30. (Key.v "tsync/shares/cache/0123-4567.data") "old";
      put ~age:30. (Key.v "tsync/shares/cache/compose-tmp/0a1b") "temp";
      put (Key.v "tsync/shares/cache/compose-tmp/2c3d") "temp";
      put ~age:30. (Option.get (Key.share_preview d "aa01")) "jpeg";
      put ~age:30. (Option.get (Key.share_preview d "aa02")) "jpeg";
      put (Option.get (Key.share_preview d "aa09")) "jpeg";
      put (Option.get (Key.share_site d "aa01")) "";
      put (Option.get (Key.share_site d "aa02")) "";
      put (Option.get (Key.share_site d "aa08")) "";
      let share_file token age =
        put ~age
          (Key.v
             (Key.prefix_to_string (Option.get (Key.share_files d token))
             ^ "0123-4567.data"))
          "file"
      in
      share_file "aa01" 1.;
      share_file "aa02" 1.;
      share_file "aa03" 30.;
      share_file "aa07" 1.;
      share "aa06"
        (Printf.sprintf {|{"v":1,"expires":%.0f,"domain":"d","type":"dir"}|}
           (now +. day));
      let build token ~record ~part =
        let record_key = Option.get (Key.share_build d token) in
        put ~age:record record_key "{}";
        put ~age:part (Key.v (Key.to_string record_key ^ ".b1d.0")) "part"
      in
      build "aa01" ~record:1. ~part:1.;
      build "aa02" ~record:1. ~part:30.;
      build "aa06" ~record:30. ~part:30.;
      let share_read = ref false in
      let watched =
        {
          main with
          get_opt =
            (fun k ->
              if Key.under Key.shares k then share_read := true;
              main.get_opt k);
        }
      in
      let composite =
        Composite.create ~domain:d
          ~data_dir:(Filename.concat root "data")
          ~owner:true ~poke:ignore
          ~knowledge:
            { Composite.is_index = (fun _ -> false); is_log = (fun _ -> false) }
          [
            { name = "main"; role = Main; store = watched };
            { name = "replica"; role = Replica; store = replica };
          ]
      in
      let module C = struct
        let domain = d
        let store = Composite.store composite
        let composite = composite
        let versioning = true
        let chunk_size_config = None
        let max_downloads = 4
        let max_chunk_buffers = 4
      end in
      let module R = Retention.Make (C) in
      let listing () =
        List.map
          (fun (e : Store.entry) -> Key.to_string e.key)
          (main.list_prefix Key.root)
      in
      let show (r : Retention.report) =
        p "versions %d, log %d, shares %d\n" r.counts.versions_deleted
          r.counts.log_deleted r.counts.shares_deleted;
        List.iter
          (fun k -> p "  delete %s\n" (alias (Key.to_string k)))
          r.deleted;
        List.iter
          (fun k ->
            p "  unparseable share left: %s\n" (alias (Key.to_string k)))
          r.unparseable_shares
      in
      p "== expire, dry run (cutoff 10 days ago)\n";
      let before = listing () in
      show (R.expire ~now ~cutoff ());
      p "dry run changed nothing: %b\n" (listing () = before);
      p "\n== expire, cancelled before it starts\n";
      let r = R.expire ~cancelled:(Fun.const true) ~now ~cutoff () in
      show r;
      p "cancelled: %b\n" r.cancelled;
      p "\n== expire, cancelled at the first share read\n";
      share_read := false;
      (match R.expire ~cancelled:(fun () -> !share_read) ~now ~cutoff () with
        | r ->
            p "ran to the end: shares %d, cancelled %b\n"
              r.counts.shares_deleted r.cancelled
        | exception Fail.E f -> p "stopped: %s\n" f.reason);
      p "\n== expiry list (§4.1): export, edit, --from\n";
      let module E = Expiry_list.Make (C) in
      let versions_of keys = List.filter (Key.under (Key.versions d)) keys in
      let sorted l = List.sort Key.compare l in
      let expired = versions_of (R.expire ~now ~cutoff ()).deleted in
      let listed, unreadable = E.entries expired in
      let text = Expiry_list.print ~domain:d ~cutoff ~now listed in
      List.iter (fun (e : Expiry_list.entry) -> p "  %s\n" e.path) listed;
      p "unreadable %d; the list resolves to the date run's versions: %b\n"
        (List.length unreadable)
        (sorted (E.resolve (Expiry_list.parse text)).matched = sorted expired);
      let kept, edited =
        match
          List.partition
            (fun l -> l <> "" && l.[0] <> '#')
            (String.split_on_char '\n' text)
        with
          | first :: rest, header -> (first, String.concat "\n" (header @ rest))
          | [], _ -> failwith "empty list"
      in
      let r = E.resolve (Expiry_list.parse edited) in
      p "a line removed: %d matched, %d rejected, %d absent\n"
        (List.length r.matched) (List.length r.rejected) (List.length r.absent);
      let others () =
        List.filter
          (fun k -> not (String.starts_with ~prefix:"tsync/d/versions/" k))
          (listing ())
      in
      let before = others () in
      let l = R.expire_listed ~apply:true r.matched in
      p "--from deleted %d; log and shares untouched: %b\n" l.versions_deleted
        (others () = before);
      p "the removed line's version is still there: %b\n"
        (List.exists
           (fun k ->
             String.starts_with ~prefix:(String.sub kept 0 19)
               (Key.leaf (Key.v k)))
           (listing ()));
      let again = E.resolve (Expiry_list.parse edited) in
      p "the same list again: %d matched, %d absent\n"
        (List.length again.matched)
        (List.length again.absent);
      let bad = E.resolve (Expiry_list.parse (kept ^ "x\nnonsense")) in
      List.iter
        (fun (n, why) -> p "  rejected line %d: %s\n" n why)
        bad.rejected;
      p "\n== expire, applied\n";
      show (R.expire ~apply:true ~now ~cutoff ());
      p "\n== the log, from a host whose clock runs a year ahead\n";
      let ahead = R.expire ~now:(now +. (365. *. day)) ~cutoff () in
      p "log entries it would delete: %d of %d\n"
        (List.length
           (List.filter (fun k -> Key.under (Key.log d) k) ahead.deleted))
        (List.length (main.list_prefix (Key.log d)));
      let dir rel =
        Fs.is_dir (Filename.concat store_root ("tsync/d/versions/" ^ rel))
      in
      p "group directories: kept %b, emptied %b, its folder %b\n"
        (dir ("0000000000a1-1/" ^ Xxh.dual "h"))
        (dir ("0000000000a7-1/" ^ Xxh.dual "gone"))
        (dir "0000000000a7-1");
      p "share held only by the replica, expired there: %b\n"
        (replica.head_opt (Option.get (Key.share "aa05")) = None);
      p "left on the store:\n";
      List.iter (fun k -> p "  %s\n" (alias k)) (listing ()));
  Test_support.finish root
