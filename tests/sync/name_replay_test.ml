(* A name-clash divert replayed after a crash (conflict-resolution §4.1, 04
   §4.7): an arrival record left behind is completed at start, and a folder it
   set aside stays at the clash name it already holds, instead of taking the
   next one. *)

open Tsync_core
open Tsync_sync
open Mock_fs
open Name_machines

let root = Filename.temp_dir "tsync-name-replay" ""

let () =
  let store_dir = Filename.concat root "store" in
  let machine ?fresh profile name =
    (name, client ?fresh ~store_dir ~under:root profile name)
  in
  let seed = machine Profiles.ext4 "seed"
  and mac = machine Profiles.apfs "mac" in
  let (module S) = snd seed in
  let show (n, m) =
    p "  %s: %s\n" n (String.concat "  " (List.map fst (tree ~dir:"r" m)))
  in
  Rt.run_sync (fun () ->
      start [seed; mac];
      attempt "seed" (fun () ->
          S.mkdir "r" ~exclusive:false;
          S.mkdir "r/Photos" ~exclusive:false;
          write (snd seed) "r/Photos/a.jpg" "a");
      settle [seed; mac];
      attempt "seed" (fun () ->
          S.mkdir "r/photos" ~exclusive:false;
          write (snd seed) "r/photos/b.jpg" "b");
      settle [seed; mac];
      p "== the Mac sets the arriving folder aside\n";
      List.iter show [seed; mac];
      let (module M) = snd mac in
      let aside = M.folder_id "r/photos (name clash)" in
      (match (aside, M.folder_id "r") with
        | Some id, Some parent ->
            (* The record the arrival left, as if the Mac stopped before
               clearing it. *)
            let state =
              Sync_state.open_ ~data_dir:(Filename.concat root "mac/data") d
            in
            Sync_state.set_arrival state
              {
                head = Some (Option.value ~default:0 (M.activity ()).position);
                view = None;
                steps =
                  [
                    Sync_state.Folder
                      (id, Some { Algebra.parent; name = "photos" });
                  ];
                before = [];
              }
        | _ -> p "  no folder at the clash name\n");
      let mac = machine ~fresh:false Profiles.apfs "mac" in
      let (module M) = snd mac in
      attempt "mac" (fun () -> M.start ~background:false ());
      p "== the Mac restarts and completes the record\n";
      show mac;
      settle [seed; mac];
      p "== after a cycle\n";
      List.iter show [seed; mac];
      p "  the folder kept its clash name: %b\n"
        (M.folder_id "r/photos (name clash)" = aside && aside <> None);
      report_failures ());
  Test_support.finish root
