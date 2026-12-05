(* publication §4.11: a pull by state merged a page at a time gives the tree
   one merge gives, name clashes included, and sets the folder's position. *)

open Tsync_core
open Tsync_store
open Tsync_checkout
open Tsync_sync

let p fmt = Printf.printf fmt

let root =
  Filename.concat
    (Filename.get_temp_dir_name ())
    (Printf.sprintf "tsync-pull-pages-%d" (Unix.getpid ()))

let d = Domain_name.v "docs"
let cache_root name = Filename.concat root (name ^ "/cache")

let trees name =
  List.map
    (Filename.concat (cache_root name))
    ["docs/manifests"; "docs/staged/manifests"]

let mount profile name =
  List.iter (fun at -> Mock_fs.Mock.mount profile ~at) (trees name)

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

let write (module E : Engine.S) path =
  E.create path ~exclusive:false;
  E.write path ~off:0 (Bigstring.of_string path);
  E.close path

let pulls = ref []

let () =
  Atomic.set Log.min_level Log.Debug;
  Atomic.set Log.sink (fun _ line ->
      match String.index_opt line ':' with
        | Some _ when String.starts_with ~prefix:"pull of " line ->
            pulls := line :: !pulls
        | _ -> ())

let listing (module E : Engine.S) dir =
  String.concat ", "
    (List.map
       (fun (e : E.entry) -> if e.is_dir then e.name ^ "/" else e.name)
       (E.list_children dir))

let pulled name page =
  mount Mock_fs.Profiles.apfs name;
  let (module B) = client ~lazy_tree:true name in
  ignore (B.pull "");
  pulls := [];
  ignore (B.pull ~page "f");
  p "== page %d\n  %s\n  f has a position: %b\n" page
    (listing (module B) "f")
    (B.pulled_at "f" <> None);
  List.iter (p "  %s\n") (List.rev !pulls)

(* A page that fails leaves the folder at no position, so the next pull reads
   it by state again and brings what the failed one did not. *)
let cut_short () =
  let tripped = ref false in
  let failing =
    Mock_fs.Profiles.profile "apfs, d.txt failing once" ~fs_type:"apfs"
      ~keeps_spelling:true
      ~slot:(fun ~dir:_ n -> Mock_fs.Profiles.casefold n)
      ~refuse:(fun ~dir:_ n ->
        if n = "d.txt" && not !tripped then (
          tripped := true;
          Some Unix.EIO)
        else None)
  in
  mount failing "E";
  let (module B) = client ~lazy_tree:true "E" in
  ignore (B.pull "");
  pulls := [];
  let failed =
    match B.pull ~page:3 "f" with _ -> "no" | exception Fail.E _ -> "yes"
  in
  p "== a page failing\n  failed: %s\n  %s\n" failed (listing (module B) "f");
  ignore (B.pull ~page:3 "f");
  p "  pulled again: %s\n" (listing (module B) "f");
  List.iter (p "  %s\n") (List.rev !pulls)

let () =
  Fs.rm_rf root;
  mount Mock_fs.Profiles.ext4 "A";
  Rt.run_sync (fun () ->
      let (module A) = client "A" in
      A.mkdir "f" ~exclusive:false;
      A.mkdir "f/sub" ~exclusive:false;
      List.iter
        (fun n -> write (module A) ("f/" ^ n))
        ["a.txt"; "b.txt"; "c.txt"; "d.txt"; "e.txt"; "Photo.jpg"; "photo.jpg"];
      A.drain ~grace:10. ();
      p "== the main\n  %s\n" (listing (module A) "f");
      List.iter
        (fun (name, page) -> pulled name page)
        [("B", 256); ("C", 3); ("D", 1)];
      cut_short ());
  List.iter
    (fun n -> List.iter (fun at -> Fs.unmount ~at) (trees n))
    ["A"; "B"; "C"; "D"; "E"];
  Test_support.finish root
