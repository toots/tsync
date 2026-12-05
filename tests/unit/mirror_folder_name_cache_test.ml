(* What the mirror remembers between lookups (Mirror.remembered) follows every
   change at once: a marker rewritten in place, another folder in the same
   place, a file renamed in a listed folder, a reverse entry rewritten. The
   sleep ages the entries past the clock's grain, so the second lookups are
   answered from what was remembered. *)

open Tsync_core
open Tsync_checkout

let marker name id =
  Folder.marker_body { name; id = Option.get (Folder_id.of_string id) }

let () =
  let cache_root = Filename.temp_dir "tsync-folder-name-cache" "" in
  let t = Mirror.create ~kind:Unknown ~cache_root (Domain_name.v "docs") in
  let a = Option.get (Folder_id.of_string "3f2a9c1b7d4e-1") in
  let b = Option.get (Folder_id.of_string "3f2a9c1b7d4f-1") in
  ignore (Mirror.record_folder t "A" a);
  ignore (Mirror.record_folder t "C" b);
  ignore (Mirror.record_folder t "D" (Folder_id.v "3f2a9c1b7d52-1"));
  ignore (Mirror.record_folder t "D/E" (Folder_id.v "3f2a9c1b7d53-1"));
  Mirror.write_file t "D/x.txt"
    (Manifest.symlink ~name:"x.txt" ~times:{ Fs.mtime = 0; created = 0 } "t");
  Unix.sleepf 2.2;
  Printf.printf "A is a folder: %b\n" (Mirror.kind t "A" = `Dir);
  Printf.printf "C is a folder: %b\n" (Mirror.kind t "C" = `Dir);
  let show rel = String.concat " " (Mirror.names t rel) in
  Printf.printf "D holds: %s\n" (show "D");
  Mirror.move_file t ~src:"D/x.txt" ~dst:"D/y.txt";
  Printf.printf "D after x.txt is renamed y.txt: %s\n" (show "D");
  Fs.durable_replace
    (Filename.concat
       (Filename.concat (Mirror.root t) "folders")
       "3f2a9c1b7d53-1")
    {|{"parent":"3f2a9c1b7d52-1","name":"F"}|};
  Printf.printf "D after E's reverse entry names F: %s\n" (show "D");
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
