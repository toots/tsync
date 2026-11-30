(* The key locks of a name-clash move (conflict-resolution §4.1): while an
   arrival's pre-pass moves a held name aside for a least name arriving, a
   local write to that name waits for the move instead of landing in the
   middle of it. *)

open Tsync_core
open Mock_fs
open Name_machines

let root = Filename.temp_dir "tsync-name-lock" ""

let () =
  let store_dir = Filename.concat root "store" in
  let machine profile name =
    (name, client ~store_dir ~under:root profile name)
  in
  let seed = machine Profiles.ext4 "seed"
  and mac = machine Profiles.apfs "mac" in
  let (module M) = snd mac in
  Rt.run_sync (fun () ->
      start [seed; mac];
      attempt "seed" (fun () ->
          (let (module S) = snd seed in
           S.mkdir "r" ~exclusive:false);
          write (snd seed) "r/report.txt" "seed");
      settle [seed; mac];
      M.create "r/report.txt" ~exclusive:false;
      attempt "seed" (fun () -> write (snd seed) "r/Report.txt" "Report");
      drain "seed" (snd seed);
      let reached = Rt.Promise.create () and release = Rt.Promise.create () in
      (Mock.before_rename :=
         fun dst ->
           if Filename.basename dst = "report (name clash).txt" then (
             Mock.before_rename := ignore;
             Rt.Promise.resolve reached ();
             Rt.Promise.await release));
      let arrival = Rt.async (fun () -> pass "mac" (snd mac)) in
      Rt.Promise.await reached;
      let wrote = Atomic.make false in
      let writing =
        Rt.async (fun () ->
            M.write "r/report.txt" ~off:0 (Bigstring.of_string "edit");
            Atomic.set wrote true)
      in
      Rt.sleep 0.3;
      p "the local write finished while the move was held: %b\n"
        (Atomic.get wrote);
      Rt.Promise.resolve release ();
      Rt.Promise.await arrival;
      Rt.Promise.await writing;
      attempt "mac" (fun () -> M.close "r/report.txt");
      settle [seed; mac];
      List.iter
        (fun (n, m) ->
          p "%s: %s\n" n
            (String.concat "  "
               (List.map (fun (path, c) -> path ^ "=" ^ c) (tree ~dir:"r" m))))
        [seed; mac];
      report_failures ());
  Test_support.finish root
