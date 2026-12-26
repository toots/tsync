(* A move with a local side inside the folder its domain is shown at (05 §4.5).
   A plain folder stands for the mount: only the paths decide. *)

open Tsync_core
open Tsync_owner

let p fmt = Printf.printf (fmt ^^ "\n%!")
let root = Printf.sprintf "/tmp/tsync-rsync-mount-%d" (Unix.getpid ())
let file name = Filename.concat root name

let () =
  Fs.rm_rf root;
  List.iter
    (fun (var, dir) ->
      Fs.mkdir_p ~perm:0o700 (file dir);
      Unix.putenv var (file dir))
    [("HOME", "home"); ("XDG_DATA_HOME", "data"); ("XDG_CACHE_HOME", "cache")]

let config =
  Tsync_config.Config.of_string
    (Printf.sprintf
       {|{"name":"test","domains":[
  {"name":"docs","symlinks":"keep","versioning":true,"extensions":[],
   "frontends":[],
   "backends":[{"type":"local","name":"main","role":"main","path":"%s/store"}]}]}|}
       root)

let masked line = Text.replace_all ~sub:root ~by:"ROOT" line

let () =
  let shown = file "top/shown" in
  let provided = file "home/Library/CloudStorage/TsyncApp-docs" in
  let write path body =
    Fs.mkdir_p (Filename.dirname path);
    Fs.write_file_for_test path body
  in
  let a = Filename.concat shown "a.txt" in
  write a "one";
  write (Filename.concat provided "a.txt") "one";
  write (file "top/shown-not/b.txt") "two";
  Unix.symlink shown (file "link");
  let inner = Filename.concat shown "inner" in
  Unix.symlink "/etc/hosts" inner;
  Rt.run_sync (fun () ->
      let dom =
        Tsync_domain.Domain.build ~owner:true config
          {
            (List.hd config.domains) with
            frontends =
              [{ ftype = "fuse"; options = [("mountPoint", S shown)] }];
          }
      in
      let (module E) = Tsync_domain.Domain.engine dom in
      E.start ~background:false ();
      let rsync ?(move = true) label (src_in_domain, src) (dst_in_domain, dst) =
        p "%s:" label;
        let io =
          {
            Jobs.out = (fun l -> p "  %s" (masked l));
            narrate = Narrate.none;
            cancelled = Fun.const false;
          }
        in
        match
          Jobs.run io dom
            (module E)
            (Rsync
               { src; src_in_domain; dst; dst_in_domain; move; dry_run = false })
        with
          | code -> p "  exit %d" code
          | exception Fail.E f -> p "  refused: %s" (masked f.reason)
      in
      let here path = (false, path) and there rel = (true, rel) in
      rsync ~move:false "a copy out of the mount" (here a) (there "a.txt");
      rsync "a move out of the mount" (here a) (there "a.txt");
      rsync "the same, through a link"
        (here (file "link/a.txt"))
        (there "a.txt");
      rsync "a move of a link in the mount" (here inner) (there "inner");
      (* macOS shows its data volume at a second path. *)
      let second = "/System/Volumes/Data" ^ Unix.realpath a in
      let second = if Sys.file_exists second then second else a in
      p "a second path to the mount is known: %b"
        (Tsync_config.Mounts.shows dom.domain second);
      rsync "a move of a folder holding the mount"
        (here (file "top"))
        (there "");
      rsync "a move into the mount" (there "a.txt") (here a);
      rsync "a move out of the File Provider's folder"
        (here (Filename.concat provided "a.txt"))
        (there "a.txt");
      p "the files are kept: %b"
        (List.for_all Sys.file_exists
           [a; inner; Filename.concat provided "a.txt"]
        && E.kind "a.txt" = `File);
      rsync "a move from a folder beside the mount"
        (here (Filename.concat shown "../shown-not/b.txt"))
        (there "b.txt");
      let shows name path =
        let d = { dom.domain with name = Domain_name.v name; frontends = [] } in
        p "%s is shown at, or under, %s: %b" name (masked path)
          (Tsync_config.Mounts.shows d path)
      in
      let library = file "home/Library/CloudStorage/TsyncApp-MediaLibrary" in
      Fs.mkdir_p library;
      shows "Media Library" (Filename.concat library "a.txt");
      shows "Media Library" (file "home");
      shows "elsewhere" (file "home"));
  Fs.rm_rf root
