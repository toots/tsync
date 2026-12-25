(* A named pipe among the files copied into the domain (05 §4.5): opening one
   waits for a writer, so it is skipped by its kind. *)

open Tsync_core

let p fmt = Printf.printf (fmt ^^ "%!")

let root =
  Filename.concat
    (Filename.get_temp_dir_name ())
    (Printf.sprintf "tsync-rsync-fifo-%d" (Unix.getpid ()))

let () =
  Fs.rm_rf root;
  let src = Filename.concat root "src" in
  Fs.mkdir_p src;
  Fs.write_file_for_test (Filename.concat src "a.txt") "one";
  let pipe = Filename.concat src "pipe" in
  Unix.mkfifo pipe 0o600;
  Rt.run_sync (fun () ->
      let (module A) = Rsync_machine.client ~root "A" in
      A.start ~background:false ();
      ignore (A.resync ());
      let r =
        A.rsync ~move:true
          ~src:{ side = Local; path = src }
          ~dst:{ side = Domain; path = "" }
          ()
      in
      p "copied %d, failed %d\n" r.copied (List.length r.failed);
      List.iter (fun (rel, why) -> p "skipped %s: %s\n" rel why) r.skipped;
      p "the pipe is kept: %b\n" (Sys.file_exists pipe));
  Test_support.finish root
