(* Share jobs (spec replication §4.3): a share written to a copy that is behind
   is pending, and its content goes ahead of the backlog. *)

open Tsync_core
open Tsync_store

let p fmt = Printf.printf (fmt ^^ "\n")
let d = Domain_name.v "d"

let root =
  Filename.concat
    (Filename.get_temp_dir_name ())
    (Printf.sprintf "tsync-pending-%d" (Unix.getpid ()))

let until what cond =
  let rec go n =
    if n = 0 then failwith ("never happened: " ^ what)
    else if not (cond ()) then (
      Rt.sleep 0.01;
      go (n - 1))
  in
  go 1000

let docs = Folder_id.v "0000000000a1-1"
let sub = Folder_id.v "0000000000a2-1"
let moved = Folder_id.v "0000000000a3-1"
let chunks name n = List.init n (fun i -> Printf.sprintf "%s, chunk %d" name i)
let times = { Tsync_core.Fs.mtime = 0; created = 0 }

(* The scene: one main, one copy, every put and delete of the copy named. *)
let scene ?(conditional = true) label f =
  let local n = Local.create ~name:n (Filename.concat root (label ^ "-" ^ n)) in
  let main = local "main" and inner = local "copy" in
  let names = Hashtbl.create 16 and log = ref [] in
  let before_put = ref ignore in
  let named k =
    match Hashtbl.find_opt names (Key.to_string k) with
      | Some n -> n
      | None when Key.under Key.shares k -> "(share)"
      | None -> Key.to_string k
  in
  let say what k = log := (what ^ named k) :: !log in
  let copy =
    {
      inner with
      put =
        (fun ?mode k b ->
          !before_put (named k);
          say "" k;
          inner.put ?mode k b);
      put_if_unchanged =
        (fun k b e ->
          !before_put (named k);
          if not conditional then
            Fail.raise_ Fail.Refused "cannot replace conditionally";
          say "settled " k;
          inner.put_if_unchanged k b e);
      delete =
        (fun k ->
          say "-" k;
          inner.delete k);
    }
  in
  let composite () =
    Composite.create ~domain:d
      ~data_dir:(Filename.concat root (label ^ "-data"))
      ~owner:true ~poke:ignore
      ~knowledge:{ is_index = (fun _ -> false); is_log = (fun _ -> false) }
      [
        { name = "main"; role = Main; store = main };
        { name = "copy"; role = Replica; store = copy };
      ]
  in
  let put ?(on = main) name k body =
    Hashtbl.replace names (Key.to_string k) name;
    on.Store.put k (Bigstring.of_string body)
  in
  let file ?on ?(n = 1) ?(edit = "") parent leaf =
    let keys =
      List.map
        (fun c ->
          let ck = Chunk_key.of_body c in
          put ?on (Printf.sprintf "[%s]" c) (Key.chunk d ck) c;
          ck)
        (chunks (leaf ^ edit) n)
    in
    let k = Key.child d parent leaf and cs = Chunking.chunk_size_min in
    put ?on leaf k
      (Manifest.make ~name:leaf ~size:(n * cs) ~times ~chunk_size:cs keys).body;
    k
  in
  let folder ?on parent leaf id =
    put ?on (leaf ^ "/anchor") (Key.anchor d id)
      (Folder.anchor_body { parent; aname = leaf });
    let k = Key.child d parent leaf in
    put ?on (leaf ^ "/") k (Folder.marker_body { name = leaf; id });
    [Key.anchor d id; k]
  in
  let share c ?(expires = 9_999_999_999) ?(while_writing = ignore) token target
      =
    let m =
      List.find
        (fun (m : Composite.member) -> m.name = "copy")
        (Composite.members c)
    in
    let key = Option.get (Key.share (String.make 32 token)) in
    let target =
      match target with
        | `File k ->
            Printf.sprintf {|"type":"file","key":"%s"|} (Key.to_string k)
        | `Dir id ->
            Printf.sprintf {|"type":"dir","folderId":"%s"|}
              (Folder_id.to_string id)
    in
    Composite.put_share c m ~token:(String.make 32 token)
      (Printf.sprintf {|{"v":1,"domain":"d","expires":%d,%s,"filename":"f"}|}
         expires target) (fun body ->
        while_writing ();
        inner.put key (Bigstring.of_string body));
    key
  in
  let state key =
    match inner.get_opt key with
      | None -> "absent"
      | Some b ->
          if
            Option.fold ~none:false ~some:Share_manifest.pending
              (Share_manifest.fields (Bigstring.to_string b))
          then "pending"
          else "ready"
  in
  let drain c =
    until "drained" (fun () ->
        List.for_all
          (fun (s : Composite.copy_stats) -> s.owed = 0)
          (Composite.copy_stats c))
  in
  let said () =
    let l = List.rev !log in
    log := [];
    List.iter (fun s -> p "  %s" s) l
  in
  p "== %s" label;
  f ~main ~inner ~copy ~composite ~file ~folder ~share ~state ~drain ~said
    ~before_put

let () =
  Fs.rm_rf root;
  Rt.run_sync (fun () ->
      scene "ahead of a backlog, across a restart"
        (fun
          ~main
          ~inner
          ~copy:_
          ~composite
          ~file
          ~folder
          ~share
          ~state
          ~drain
          ~said
          ~before_put:_
        ->
          let c = composite () in
          let old = file Folder_id.root "old.txt" in
          let docs_keys = folder Folder_id.root "docs" docs in
          let a = file docs "a.txt" in
          let sub_keys = folder docs "sub" sub in
          let b = file sub "b.txt" in
          (* A marker its folder's anchor disowns is not followed. *)
          let _ = folder Folder_id.root "elsewhere" moved in
          let stray = Key.child d docs "elsewhere" in
          main.Store.put stray
            (Bigstring.of_string
               (Folder.marker_body { name = "elsewhere"; id = moved }));
          let hidden = file moved "hidden.txt" in
          let held = file docs "held.txt" in
          ignore (file ~on:inner docs "held.txt");
          let gone = file ~on:inner docs "gone.txt" in
          let late = file Folder_id.root "late.txt" in
          ignore hidden;
          List.iter (Composite.owe c)
            ((old :: docs_keys) @ [a] @ sub_keys @ [b; gone; late]);
          ignore held;
          let folder_share = share c 'a' (`Dir docs) in
          let file_share = share c 'b' (`File late) in
          p "the folder's share %s, the file's %s" (state folder_share)
            (state file_share);
          said ();
          let c = composite () in
          Composite.start c;
          drain c;
          said ();
          p "the folder's share %s, the file's %s" (state folder_share)
            (state file_share));
      scene "a long job yields"
        (fun
          ~main:_
          ~inner:_
          ~copy:_
          ~composite
          ~file
          ~folder:_
          ~share
          ~state
          ~drain
          ~said
          ~before_put
        ->
          let c = composite () in
          let long = file ~n:4 Folder_id.root "long.mkv" in
          let small = file Folder_id.root "small.pdf" in
          let reached = Atomic.make false and go = Atomic.make false in
          (before_put :=
             fun name ->
               if name = "[long.mkv, chunk 1]" then (
                 Atomic.set reached true;
                 until "the share was made" (fun () -> Atomic.get go)));
          Composite.start c;
          List.iter (Composite.owe c) [long; small];
          until "chunk 1" (fun () -> Atomic.get reached);
          let key = share c 'c' (`File small) in
          p "the share: %s" (state key);
          Atomic.set go true;
          drain c;
          said ();
          p "the share: %s" (state key));
      scene "a current copy, a revoked share, an expired one"
        (fun
          ~main:_
          ~inner
          ~copy:_
          ~composite
          ~file
          ~folder:_
          ~share
          ~state
          ~drain
          ~said
          ~before_put:_
        ->
          let c = composite () in
          let here = file Folder_id.root "here.txt" in
          ignore (file ~on:inner Folder_id.root "here.txt");
          p "of a file held, nothing owed: %s"
            (state (share c 'd' (`File here)));
          let missing = file Folder_id.root "missing.txt" in
          let revoked = share c 'e' (`File missing) in
          p "of a file missing, nothing owed: %s" (state revoked);
          ignore (inner.delete revoked);
          let expired = share c ~expires:1 'f' (`File missing) in
          Composite.start c;
          drain c;
          said ();
          p "revoked: %s; expired: %s" (state revoked) (state expired));
      scene "a rescan while the link is written, a revoke as it is settled"
        (fun
          ~main:_
          ~inner
          ~copy:_
          ~composite
          ~file
          ~folder:_
          ~share
          ~state
          ~drain
          ~said
          ~before_put
        ->
          let c = composite () in
          Composite.start c;
          let first = file Folder_id.root "first.txt" in
          let key =
            share c 'a' (`File first) ~while_writing:(fun () ->
                Composite.rescan c;
                Rt.sleep 0.2)
          in
          drain c;
          p "rescanned: %s" (state key);
          let second = file Folder_id.root "second.txt" in
          let revoked = Option.get (Key.share (String.make 32 'b')) in
          (before_put :=
             fun name ->
               if name = "(share)" then ignore (inner.Store.delete revoked));
          ignore (share c 'b' (`File second));
          drain c;
          said ();
          p "revoked: %s" (state revoked));
      let same main inner k = main.Store.get_opt k = inner.Store.get_opt k in
      scene "edits while the job runs"
        (fun
          ~main
          ~inner
          ~copy:_
          ~composite
          ~file
          ~folder
          ~share
          ~state
          ~drain
          ~said
          ~before_put
        ->
          let c = composite () in
          let folder_keys = folder Folder_id.root "docs" docs in
          let a = file docs "a.txt" in
          let b = file docs "b.txt" in
          let alone = file Folder_id.root "alone.txt" in
          List.iter (Composite.owe c) (folder_keys @ [a; b; alone]);
          let edited = Hashtbl.create 4 in
          let edit_at name f =
            if not (Hashtbl.mem edited name) then (
              Hashtbl.replace edited name ();
              f ())
          in
          let at_settling = ref [] and brought = ref None in
          (before_put :=
             function
             | ("a.txt" | "b.txt") as n -> (
                 match !brought with
                   | None -> brought := Some n
                   | Some first when first <> n ->
                       edit_at "folder" (fun () ->
                           Composite.owe c (file ~edit:", edited" docs first))
                   | Some _ -> ())
             | "alone.txt" as n ->
                 edit_at n (fun () ->
                     Composite.owe c
                       (file ~edit:", edited" Folder_id.root "alone.txt"))
             | "(share)" ->
                 at_settling :=
                   ( same main inner a && same main inner b,
                     same main inner alone )
                   :: !at_settling
             | _ -> ());
          let folder_share = share c 'a' (`Dir docs) in
          let file_share = share c 'b' (`File alone) in
          Composite.start c;
          drain c;
          said ();
          (match !at_settling with
            | [(folder_current, _); (_, file_current)] ->
                p "current when settled: the file %b, the folder's %b"
                  file_current folder_current
            | l -> p "settled %d times" (List.length l));
          p "the folder's share %s, the file's %s" (state folder_share)
            (state file_share));
      scene ~conditional:false "a store that cannot replace conditionally"
        (fun
          ~main:_
          ~inner:_
          ~copy:_
          ~composite
          ~file
          ~folder:_
          ~share
          ~state
          ~drain
          ~said
          ~before_put:_
        ->
          let c = composite () in
          let key = share c 'a' (`File (file Folder_id.root "a.txt")) in
          p "the share: %s" (state key);
          Composite.start c;
          drain c;
          said ();
          p "the share: %s" (state key));
      scene "what else the log owes"
        (fun
          ~main:_
          ~inner
          ~copy:_
          ~composite
          ~file
          ~folder
          ~share
          ~state
          ~drain:_
          ~said:_
          ~before_put:_
        ->
          let c = composite () in
          ignore (folder ~on:inner Folder_id.root "docs" docs);
          ignore (folder Folder_id.root "docs" docs);
          ignore (folder docs "sub" sub);
          ignore (folder ~on:inner docs "sub" sub);
          let held = file docs "held.txt" in
          ignore (file ~on:inner docs "held.txt");
          let elsewhere = folder Folder_id.root "elsewhere" moved in
          Composite.owe c (file Folder_id.root "other.txt");
          List.iter (Composite.owe c) (file moved "far.txt" :: elsewhere);
          p "nothing of them: the file %s, its folder %s"
            (state (share c 'a' (`File held)))
            (state (share c 'b' (`Dir docs)));
          Composite.owe c (file sub "deep.txt");
          p "a file two folders down: the file %s, its folder %s, the domain %s"
            (state (share c 'c' (`File held)))
            (state (share c 'd' (`Dir docs)))
            (state (share c 'e' (`Dir Folder_id.root)));
          let newer = file ~edit:", edited" docs "held.txt" in
          p "an older version held: %s" (state (share c 'f' (`File newer)))));
  Test_support.finish root
