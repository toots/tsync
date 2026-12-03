(* A folder's recorded name is remembered between lookups (Mirror.folder_name):
   a marker rewritten in place, or another folder in the same place, is seen at
   once. The sleep lets the folders age past the clock's grain, so the second
   lookups are answered from what was remembered. *)

open Tsync_core
open Tsync_checkout

let marker name id =
  Folder.marker_body { name; id = Option.get (Folder_id.of_string id) }

let () =
  let cache_root = Filename.temp_dir "tsync-folder-name-cache" "" in
  let t = Mirror.create ~cache_root (Domain_name.v "docs") in
  let a = Option.get (Folder_id.of_string "3f2a9c1b7d4e-1") in
  let b = Option.get (Folder_id.of_string "3f2a9c1b7d4f-1") in
  ignore (Mirror.record_folder t "A" a);
  ignore (Mirror.record_folder t "C" b);
  Unix.sleepf 2.2;
  Printf.printf "A is a folder: %b\n" (Mirror.kind t "A" = `Dir);
  Printf.printf "C is a folder: %b\n" (Mirror.kind t "C" = `Dir);
  Fs.durable_replace
    (Filename.concat (Mirror.path t "A") ".tsync-dir")
    (marker "Z" "3f2a9c1b7d50-1");
  Printf.printf "A after its marker names Z: %s\n"
    (Option.value ~default:"no clash" (Mirror.clash t "A"));
  let c = Mirror.path t "C" in
  Fs.rm_rf c;
  Fs.mkdir_p c;
  Fs.durable_replace
    (Filename.concat c ".tsync-dir")
    (marker "Y" "3f2a9c1b7d51-1");
  Printf.printf "C after another folder takes its place: %s\n"
    (Option.value ~default:"no clash" (Mirror.clash t "C"));
  Fs.rm_rf cache_root
