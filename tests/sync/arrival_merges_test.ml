(* What an arrival costs in merges (publication §4.4, android §3.2): the merge
   is decided once before the key locks and once under them, counted by the
   reads of a pending file's staged manifest; a pull of a folder no page
   concerns writes no arrival record. *)

open Tsync_core
open Tsync_store
open Tsync_checkout
open Tsync_sync

let p fmt = Printf.printf fmt

let root =
  Filename.concat
    (Filename.get_temp_dir_name ())
    (Printf.sprintf "tsync-arrival-merges-%d" (Unix.getpid ()))

let d = Domain_name.v "docs"
let cache_root name = Filename.concat root (name ^ "/cache")
let data_dir name = Filename.concat root (name ^ "/data")

let manifests_dir =
  List.fold_left Filename.concat (cache_root "B")
    ["docs"; "staged"; "manifests"]

let sync_dir = List.fold_left Filename.concat (data_dir "B") ["sync"; "docs"]
let manifest_reads = ref 0
let arrival_records = ref 0

let mock ~at =
  Mock_fs.Mock.backend (Mock_fs.Mock.create Mock_fs.Profiles.ext4) ~at

let mount () =
  let manifests = mock ~at:manifests_dir in
  let counted f path =
    if Filename.basename path = "mine.txt" then incr manifest_reads;
    f path
  in
  Fs.mount ~at:manifests_dir
    {
      manifests with
      stat = counted manifests.stat;
      read = counted manifests.read;
    };
  let sync = mock ~at:sync_dir in
  Fs.mount ~at:sync_dir
    {
      sync with
      rename =
        (fun src dst ->
          if Filename.basename dst = "arrival" then incr arrival_records;
          sync.rename src dst);
    }

let client ?(lazy_tree = false) name : (module Engine.S) =
  let data_dir = data_dir name in
  let store = Local.create ~name:"main" (Filename.concat root "store") in
  let composite =
    Composite.create ~domain:d ~data_dir ~owner:true ~poke:ignore
      ~knowledge:{ is_index = (fun _ -> false); is_log = (fun _ -> false) }
      [{ name = "main"; role = Main; store }]
  in
  let module C = struct
    let domain = d
    let store = Composite.store composite
    let composite = composite
    let versioning = false
    let chunk_size_config = Some 4
    let max_downloads = 4
    let max_chunk_buffers = 4
    let cache_root = cache_root name
    let data_dir = data_dir
    let client_uuid = Identity.client_uuid data_dir
    let client_name = name
    let cache_chunk_size = 8
    let max_cache = None
    let max_uploads = 1
    let read_only = false
    let symlinks = `Keep
    let lazy_tree = lazy_tree
    let projects_all = false
    let settings _ = (Tuning.default, symlinks)
  end in
  let e = (module Engine.Make (C) : Engine.S) in
  let (module E) = e in
  E.start ~background:false ();
  e

let write (module E : Engine.S) path =
  E.create path ~exclusive:false;
  E.write path ~off:0 (Bigstring.of_string path);
  E.close path

let publish (module E : Engine.S) paths =
  List.iter (write (module E)) paths;
  E.drain ~grace:10. ()

let arrival_reads (module A : Engine.S) (module B : Engine.S) files =
  publish
    (module A)
    (List.init files (fun i -> Printf.sprintf "in/%d-%02d" files i));
  manifest_reads := 0;
  ignore (B.pull "in");
  p "  an arrival of %2d entries: %d reads of the pending manifest\n" files
    !manifest_reads

let () =
  Fs.rm_rf root;
  mount ();
  Rt.run_sync (fun () ->
      let a = client "A" in
      let (module A) = a in
      A.mkdir "in" ~exclusive:false;
      A.mkdir "quiet" ~exclusive:false;
      A.drain ~grace:10. ();
      let b = client ~lazy_tree:true "B" in
      let (module B) = b in
      List.iter (fun dir -> ignore (B.pull dir)) [""; "in"; "quiet"];
      p "== merges decided per arrival, with a file pending\n";
      write b "in/mine.txt";
      arrival_reads a b 1;
      arrival_reads a b 20;
      p "== a pull a page at a time, no page concerning the folder\n";
      publish a (List.init 8 (Printf.sprintf "in/later-%d"));
      arrival_records := 0;
      p "  changed: %b\n" (B.pull ~page:1 "quiet");
      p "  arrival records written: %d\n" !arrival_records);
  Fs.unmount ~at:manifests_dir;
  Fs.unmount ~at:sync_dir;
  Test_support.finish root
