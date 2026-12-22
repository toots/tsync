(* A sync-state record that does not decode (spec 03 §2.7–2.8): discarded with
   the position, so that the client has none after a restart too and arrives by
   state, while its other before-values stay pending. *)

open Tsync_core
open Tsync_sync

let p fmt = Printf.printf (fmt ^^ "\n")

let data_dir =
  Filename.concat
    (Filename.get_temp_dir_name ())
    (Printf.sprintf "tsync-discard-state-%d" (Unix.getpid ()))

let d = Domain_name.v "photos"
let sub = Folder_id.v "3f9a0c1b2d4e-40b"
let state_dir = List.fold_left Filename.concat data_dir ["sync"; "photos"]
let torn = Filename.concat state_dir ("before/d-" ^ Folder_id.to_string sub)

let position state =
  match Sync_state.position state with
    | Some n -> string_of_int n
    | None -> "none"

let report what state =
  p "%s: position %s, pending %d, the torn record on disk %b" what
    (position state)
    (Sync_state.pending_count state)
    (Fs.exists torn)

let () =
  Fs.rm_rf data_dir;
  let state = Sync_state.open_ ~data_dir d in
  Sync_state.set_position state 12;
  Sync_state.record_folder state sub
    (Some { Algebra.parent = Folder_id.root; name = "Photos" });
  Sync_state.record_file state
    { Algebra.parent = Folder_id.root; name = "top.txt" }
    None;
  report "written" state;
  Fs.write_file_for_test torn "{torn";
  report "opened on a torn before-value" (Sync_state.open_ ~data_dir d);
  report "restarted" (Sync_state.open_ ~data_dir d);
  let state = Sync_state.open_ ~data_dir d in
  Sync_state.set_position state 12;
  Fs.write_file_for_test (Filename.concat state_dir "in-flight") "not json";
  p "a torn in-flight record reads as none: %b"
    (Sync_state.in_flight state = None);
  p "restarted: position %s" (position (Sync_state.open_ ~data_dir d));
  Fs.rm_rf data_dir
