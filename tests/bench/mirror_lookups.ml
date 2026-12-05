(* Mirror lookups and listings on a tree built on disk: µs per call, each call
   timed after a first pass, and the words the mirror holds after the walk.
   Usage: mirror_lookups <dir> <fanout> <files per leaf folder>. *)

open Tsync_core
open Tsync_checkout

let d = Domain_name.v "docs"
let link name = Manifest.symlink ~name ~times:{ Fs.mtime = 0; created = 0 } "t"

let time what n f =
  f ();
  let t = Unix.gettimeofday () in
  f ();
  Printf.printf "%-28s %8.1f µs\n%!" what
    ((Unix.gettimeofday () -. t) /. Float.of_int n *. 1e6)

let () =
  let dir = Sys.argv.(1)
  and fanout = int_of_string Sys.argv.(2)
  and per = int_of_string Sys.argv.(3) in
  let cache_root = Filename.concat dir (string_of_int (Unix.getpid ())) in
  let t = Mirror.create ~cache_root d in
  let ids = ref 0 in
  let folder rel =
    incr ids;
    ignore
      (Mirror.record_folder ~durable:false t rel
         (Option.get
            (Folder_id.of_string (Printf.sprintf "3f2a9c1b%04x-1" !ids))))
  in
  let rec build rel depth =
    if depth = 0 then
      List.init per (fun i ->
          let f = Names.join rel (Printf.sprintf "File %03d.txt" i) in
          Mirror.write_file ~durable:false t f (link (Names.leaf_of f));
          f)
    else
      List.concat_map
        (fun i ->
          let sub = Names.join rel (Printf.sprintf "Folder %d" i) in
          folder sub;
          build sub (depth - 1))
        (List.init fanout Fun.id)
  in
  let files = build "" 4 in
  let leaves = List.sort_uniq compare (List.map Names.parent_of files) in
  Printf.printf "%d files in %d leaf folders\n%!" (List.length files)
    (List.length leaves);
  Unix.sleepf 2.1;
  let n = List.length files and nl = List.length leaves in
  let each l f () = List.iter (fun x -> ignore (f x)) l in
  time "file lookup (manifest)" n (each files (Mirror.manifest t));
  time "file kind" n (each files (Mirror.kind t));
  time "folder kind" nl (each leaves (Mirror.kind t));
  time "folder id" nl (each leaves (Mirror.folder_id t));
  time "folder names" nl (each leaves (Mirror.names t));
  time "folder list" nl (each leaves (Mirror.list t));
  Printf.printf "%-28s %8.2f MiB\n" "held by the mirror"
    (Float.of_int (Obj.reachable_words (Obj.repr t) * 8) /. 1048576.);
  Fs.rm_rf cache_root
