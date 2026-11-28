(* A folder move interrupted after the rename and before its marker is
   rewritten (Mirror.move_folder): the reverse entry, written first, still finds
   the folder at its new place. *)

open Tsync_core
open Tsync_checkout

let () =
  let cache_root = Filename.temp_dir "tsync-move-crash" "" in
  let t = Mirror.create ~cache_root (Domain_name.v "docs") in
  let id = Option.get (Folder_id.of_string "3f2a9c1b7d4e-1") in
  ignore (Mirror.record_folder t "A" id);
  let manifests = Filename.concat (Mirror.root t) "manifests" in
  (* The state the crash leaves: reverse entry rewritten, directory renamed,
     marker still recording the old name. *)
  Fs.durable_replace
    (Filename.concat
       (Filename.concat (Mirror.root t) "folders")
       (Folder_id.to_string id))
    (Yojson.Safe.to_string
       (`Assoc
          [
            ("parent", `String Folder_id.(to_string root)); ("name", `String "B");
          ]));
  Fs.rename (Filename.concat manifests "A") (Filename.concat manifests "B");
  Printf.printf "B is a folder: %b\n" (Mirror.kind t "B" = `Dir);
  Printf.printf "B has the id: %b\n" (Mirror.folder_id t "B" = Some id);
  Printf.printf "the id leads to: %s\n"
    (Option.value ~default:"nothing" (Mirror.key_of_id t id));
  Mirror.move_folder t ~src:"B" ~dst:"C";
  Printf.printf "moved on to C: %b\n" (Mirror.folder_id t "C" = Some id);
  Fs.rm_rf cache_root
