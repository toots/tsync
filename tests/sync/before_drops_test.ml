(* The directory fsyncs of the before-values a commit drops (publication §4.5,
   [Won]): one for the whole batch, counted on a test filesystem mounted at
   the before-value directory. *)

open Tsync_core
open Tsync_store
open Tsync_checkout
open Tsync_sync

let p fmt = Printf.printf fmt
let files = 20

let root =
  Filename.concat
    (Filename.get_temp_dir_name ())
    (Printf.sprintf "tsync-before-drops-%d" (Unix.getpid ()))

let d = Domain_name.v "docs"
let data_dir = Filename.concat root "a/data"

let before_dir =
  List.fold_left Filename.concat data_dir ["sync"; "docs"; "before"]

let fsyncs = ref 0

let mount () =
  let b =
    Mock_fs.Mock.backend
      (Mock_fs.Mock.create Mock_fs.Profiles.ext4)
      ~at:before_dir
  in
  Fs.mount ~at:before_dir
    {
      b with
      fsync_dir =
        (fun dir ->
          if dir = before_dir then incr fsyncs;
          b.fsync_dir dir);
    }

let client () : (module Engine.S) =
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
    let cache_root = Filename.concat root "a/cache"
    let data_dir = data_dir
    let client_uuid = Identity.client_uuid data_dir
    let client_name = "a"
    let cache_chunk_size = 8
    let max_cache = None
    let max_uploads = 1
    let read_only = false
    let symlinks = `Keep
    let lazy_tree = false
    let projects_all = false
    let settings _ = (Tuning.default, symlinks)
  end in
  (module Engine.Make (C))

let () =
  Fs.rm_rf root;
  mount ();
  Rt.run_sync (fun () ->
      let (module E) = client () in
      E.start ~background:false ();
      for i = 1 to files do
        let path = Printf.sprintf "f%02d" i in
        E.create path ~exclusive:false;
        E.write path ~off:0 (Bigstring.of_string path);
        E.close path
      done;
      while E.pending_uploads () > 0 do
        Rt.sleep 0.02
      done;
      fsyncs := 0;
      let r = E.resync () in
      p "%d committed, %d pending\n" r.committed r.pending;
      p "before-value records left: %d\n" (List.length (Fs.readdir before_dir));
      p "before-value directory fsyncs during the commit: %d\n" !fsyncs);
  Fs.unmount ~at:before_dir;
  Test_support.finish root
