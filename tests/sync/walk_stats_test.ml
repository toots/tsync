(* What listing and walking a deep folder costs in mirror lookups (04 §2.3,
   android §3.2): each child is resolved from its folder, not from the root,
   counted as the lstats of a test filesystem mounted at the mirror. *)

open Tsync_core
open Tsync_store
open Tsync_checkout
open Tsync_sync

let p fmt = Printf.printf fmt

let root =
  Filename.concat
    (Filename.get_temp_dir_name ())
    (Printf.sprintf "tsync-walk-stats-%d" (Unix.getpid ()))

let d = Domain_name.v "docs"
let deep = "a/b/c/d/e/f"
let cache_root name = Filename.concat root (name ^ "/cache")
let mirror_dir name = Filename.concat (cache_root name) "docs/manifests"
let lstats = ref 0

let mount name =
  let at = mirror_dir name in
  let b =
    Mock_fs.Mock.backend (Mock_fs.Mock.create Mock_fs.Profiles.ext4) ~at
  in
  let counted f path =
    incr lstats;
    f path
  in
  Fs.mount ~at { b with lstat = counted b.lstat; stat = counted b.stat }

let client ?(lazy_tree = false) name : (module Engine.S) =
  let data_dir = Filename.concat root (name ^ "/data") in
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

let counted what f =
  lstats := 0;
  let n = f () in
  p "  %-40s %d lstats\n" (Printf.sprintf "%s (%d):" what n) !lstats

let ancestors path =
  let rec up acc = function
    | [] -> acc
    | c :: rest ->
        let dir = match acc with [] -> c | parent :: _ -> parent ^ "/" ^ c in
        up (dir :: acc) rest
  in
  List.rev (up [] (String.split_on_char '/' path))

let measure children =
  Fs.rm_rf root;
  mount "A";
  mount "B";
  Rt.run_sync (fun () ->
      let (module A) = client "A" in
      List.iter (fun dir -> A.mkdir dir ~exclusive:false) (ancestors deep);
      for i = 1 to children do
        A.mkdir (Printf.sprintf "%s/s%02d" deep i) ~exclusive:false
      done;
      A.drain ~grace:10. ();
      p "== %d folders at depth %d\n" children (List.length (ancestors deep) + 1);
      counted "list_children" (fun () -> List.length (A.list_children deep));
      A.keep_offline deep;
      counted "kept_files" (fun () -> List.length (A.kept_files deep));
      counted "unkeep" (fun () ->
          A.unkeep deep;
          0);
      let (module B) = client ~lazy_tree:true "B" in
      List.iter
        (fun dir -> ignore (B.pull dir))
        (("" :: ancestors deep)
        @ List.init children (fun i -> Printf.sprintf "%s/s%02d" deep (i + 1)));
      counted "a pass walking the held folders" (fun () ->
          let pass =
            B.pull_pass ~stop:(fun () -> false) ~fresh:(fun _ -> true) ()
          in
          pass.held));
  Fs.unmount ~at:(mirror_dir "A");
  Fs.unmount ~at:(mirror_dir "B")

let () =
  List.iter measure [10; 20];
  Test_support.finish root
