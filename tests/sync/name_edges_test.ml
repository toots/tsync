(* Name clashes at the edges of the mirror (01 §2.8, conflict-resolution §4.1):
   a file and a folder the filesystem takes for one name, a kept file renamed
   in another case, a local rename racing a local create onto conflated names,
   staged edits listed after a folder move stopped before its marker was
   rewritten, and a folder move whose rename fails. *)

open Tsync_core
open Tsync_checkout
open Mock_fs
open Name_machines

let root = Filename.temp_dir "tsync-name-edges" ""

let show (n, m) dir =
  p "  %s: %s\n" n
    (String.concat "  "
       (List.map (fun (path, c) -> path ^ "=" ^ c) (tree ~dir m)))

let () =
  let store_dir = Filename.concat root "store" in
  let machine profile name =
    (name, client ~store_dir ~under:root profile name)
  in
  let seed = machine Profiles.ext4 "seed"
  and mac = machine Profiles.apfs "mac" in
  let (module S) = snd seed and (module M) = snd mac in
  Rt.run_sync (fun () ->
      start [seed; mac];
      p "== a file and a folder in one arrival\n";
      attempt "seed" (fun () ->
          S.mkdir "f" ~exclusive:false;
          S.mkdir "f/report" ~exclusive:false;
          write (snd seed) "f/report/a.txt" "a";
          write (snd seed) "f/Report" "file";
          S.mkdir "g" ~exclusive:false;
          S.mkdir "g/Report" ~exclusive:false;
          write (snd seed) "g/Report/b.txt" "b";
          write (snd seed) "g/report" "file");
      settle [seed; mac];
      List.iter (fun m -> show m "f") [seed; mac];
      List.iter (fun m -> show m "g") [seed; mac];
      report_failures ();
      Hashtbl.reset failed;
      p "== a kept file renamed in another case\n";
      attempt "mac" (fun () ->
          M.mkdir "k" ~exclusive:false;
          write (snd mac) "k/notes.txt" "n");
      settle [seed; mac];
      attempt "mac" (fun () ->
          M.keep_offline "k/notes.txt";
          M.rename ~src:"k/notes.txt" ~dst:"k/Notes.txt" ~exclusive:false);
      p "  Notes.txt kept: %b, notes.txt kept: %b\n"
        (Mirror.is_kept M.mirror "k/Notes.txt")
        (Mirror.is_kept M.mirror "k/notes.txt");
      p "== a rename and a create onto conflated names at once\n";
      attempt "mac" (fun () ->
          M.mkdir "c" ~exclusive:false;
          write (snd mac) "c/a.txt" "a");
      settle [seed; mac];
      let reached = Rt.Promise.create () and release = Rt.Promise.create () in
      (Mock.before_rename :=
         fun dst ->
           if Filename.basename dst = "report.txt" then (
             Mock.before_rename := ignore;
             Rt.Promise.resolve reached ();
             Rt.Promise.await release));
      let renaming =
        Rt.async (fun () ->
            attempt "rename" (fun () ->
                M.rename ~src:"c/a.txt" ~dst:"c/report.txt" ~exclusive:false))
      in
      Rt.Promise.await reached;
      let created = Atomic.make false in
      let creating =
        Rt.async (fun () ->
            attempt "create" (fun () ->
                write (snd mac) "c/Report.txt" "R";
                Atomic.set created true))
      in
      Rt.sleep 0.3;
      p "  the create finished while the rename was held: %b\n"
        (Atomic.get created);
      Rt.Promise.resolve release ();
      Rt.Promise.await renaming;
      Rt.Promise.await creating;
      settle [seed; mac];
      List.iter (fun m -> show m "c") [seed; mac];
      report_failures ();
      Hashtbl.reset failed;
      p "== staged edits after a folder move stopped before its marker\n";
      let e2 = machine Profiles.ext4 "e2" in
      let (module E) = snd e2 in
      attempt "e2" (fun () ->
          E.start ~background:false ();
          E.mkdir "A" ~exclusive:false;
          E.create "A/x.txt" ~exclusive:false;
          E.write "A/x.txt" ~off:0 (Bigstring.of_string "x");
          E.close "A/x.txt";
          E.rename ~src:"A" ~dst:"B" ~exclusive:false);
      let dir = Filename.concat root "e2/cache/docs/manifests/B" in
      (match E.folder_id "B" with
        | Some id ->
            Fs.replace
              (Filename.concat dir ".tsync-dir")
              (Folder.marker_body { name = "A"; id })
        | None -> p "  no folder B\n");
      let staged =
        Staged.create ~cache_root:(Filename.concat root "e2/cache") d
      in
      p "  staged: %s\n"
        (String.concat " " (List.map fst (Staged.edits staged)));
      p "== a folder move whose rename fails\n";
      attempt "e2" (fun () -> E.mkdir "P" ~exclusive:false);
      (Mock.before_rename :=
         fun dst ->
           if Filename.basename dst = "Q" then (
             Mock.before_rename := ignore;
             raise (Unix.Unix_error (Unix.EACCES, "rename", dst))));
      p "  the rename failed: %b\n"
        (match E.rename ~src:"P" ~dst:"Q" ~exclusive:false with
          | () -> false
          | exception Fail.E _ -> true);
      p "  the folder's id resolves to %s\n"
        (match Option.bind (E.folder_id "P") (Mirror.key_of_id E.mirror) with
          | Some k -> k
          | None -> "nothing");
      report_failures ());
  Test_support.finish root
