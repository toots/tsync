(* The key locks of a name-clash move (conflict-resolution §4.1): while an
   arrival's pre-pass moves a held name aside for a least name arriving, a
   local write to that name waits for the move instead of landing in the
   middle of it.

   Once the move is done, the write and the main's file race for the name, so
   the write either lands and is moved aside in turn or is refused as a clash
   (01 §2.8). *)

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
      let wrote = Atomic.make false and refused = Atomic.make false in
      let writing =
        Rt.async (fun () ->
            match
              M.write "r/report.txt" ~off:0 (Bigstring.of_string "edit")
            with
              | () -> Atomic.set wrote true
              | exception Fail.E { kind = Exists; _ } -> Atomic.set refused true)
      in
      Rt.sleep 0.3;
      p "the local write finished while the move was held: %b\n"
        (Atomic.get wrote);
      Rt.Promise.resolve release ();
      Rt.Promise.await arrival;
      Rt.Promise.await writing;
      attempt "mac" (fun () -> M.close "r/report.txt");
      settle [seed; mac];
      let landed = ("r/report (name clash 2).txt", "edit") in
      List.iter
        (fun (n, m) ->
          let files = tree ~dir:"r" m in
          p "%s: %s\n" n
            (String.concat "  "
               (List.filter_map
                  (fun ((path, c) as file) ->
                    if file = landed then None else Some (path ^ "=" ^ c))
                  files));
          p "%s: the write landed or was refused: %b\n" n
            (List.mem landed files <> Atomic.get refused))
        [seed; mac];
      report_failures ());
  Test_support.finish root
