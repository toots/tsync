(* 07 §5.3 [ls], through the CLI given as argv 1 with no owner running: the
   order, each availability, a staged edit over a published file and alone, the
   deleted files of one folder, and the refusals. *)

open Tsync_core
open Tsync_checkout

let root = Printf.sprintf "/tmp/tsync-ls-%d" (Unix.getpid ())
let file name = Filename.concat root name

let () =
  Fs.rm_rf root;
  List.iter
    (fun (var, dir) ->
      Fs.mkdir_p ~perm:0o700 (file dir);
      Unix.putenv var (file dir))
    [("HOME", "home"); ("XDG_DATA_HOME", "data"); ("XDG_CACHE_HOME", "cache")];
  Unix.putenv "TSYNC_CONFIG_JSON"
    (Printf.sprintf
       {|{"name":"test","domains":[
  {"name":"docs","symlinks":"keep","versioning":true,"extensions":[],"frontends":[],
   "backends":[{"type":"local","name":"main","role":"main","path":"%s/store"}]}]}|}
       root)

(* Its exit code and both outputs. *)
let tsync args =
  let out = file "out" in
  let fd = Unix.openfile out [O_WRONLY; O_CREAT; O_TRUNC; O_CLOEXEC] 0o600 in
  let pid =
    Unix.create_process Sys.argv.(1)
      (Array.of_list ("tsync" :: args))
      Unix.stdin fd fd
  in
  Unix.close fd;
  match Unix.waitpid [] pid with
    | _, WEXITED code -> (code, Fs.read_file out)
    | _ -> failwith "tsync was killed"

let setup args =
  match tsync args with
    | 0, _ -> ()
    | code, out ->
        Printf.ksprintf failwith "%s: exit %d: %s" (String.concat " " args) code
          out

(* A pin's deadline is the day of the run. *)
let masked line =
  let pinned = "pinned until " in
  if String.starts_with ~prefix:pinned line then (
    let from = String.length pinned + String.length "YYYY-MM-DD HH:MM" in
    pinned ^ "<time>" ^ String.sub line from (String.length line - from))
  else line

let ls args =
  let code, out = tsync ("ls" :: args) in
  Printf.printf "$ tsync ls %s\n" (String.concat " " args);
  List.iter
    (fun l -> if l <> "" then Printf.printf "  %s\n" (masked l))
    (String.split_on_char '\n' out);
  Printf.printf "  exit %d\n%!" code

let stage path content =
  let cache_root = Tsync_config.Paths.cache_root () in
  if not (Fs.is_dir (Filename.concat cache_root "docs")) then
    failwith "the domain's cache is not where the test stages";
  let staged = Staged.create ~cache_root (Domain_name.v "docs") in
  let body = Staged.new_body_id () in
  let size = String.length content in
  Fs.mkdir_p (Filename.dirname (Staged.whole_path staged body));
  Fs.write_file_for_test (Staged.whole_path staged body) content;
  Staged.write staged path
    {
      name = Names.leaf_of path;
      size;
      times = { mtime = 0; created = 0 };
      chunk_size = 1024;
      content = Whole { body; h1 = None };
      state = Owed;
    }

let () =
  List.iter
    (fun (path, content) ->
      let path = file ("seed/" ^ path) in
      Fs.mkdir_p (Filename.dirname path);
      Fs.write_file_for_test path content)
    [
      ("Zebra.txt", "zebra");
      ("apple.txt", "apple pie");
      ("kept.txt", "kept");
      ("pinned.txt", "pinned");
      ("gone.txt", "gone");
      ("Music/take one.wav", "take");
      ("Music/lost.wav", "lost");
    ];
  setup ["import"; file "seed"];
  setup ["cache"; "--evict"; ":"];
  setup ["cache"; "--fetch"; "pinned.txt"];
  setup ["cache"; "--fetch"; "--keep"; "forever"; "kept.txt"];
  ls [];
  ls ["docs:Music/"];
  setup ["rsync"; "--move"; ":gone.txt"; file "taken.txt"];
  setup ["rsync"; "--move"; ":Music/lost.wav"; file "taken.wav"];
  ls ["--deleted"];
  ls ["--deleted"; "Music"];
  stage "Zebra.txt" "a longer zebra";
  stage "Music/new.wav" "new";
  ls [];
  ls ["Music"];
  ls ["nowhere"];
  ls ["apple.txt"];
  ls ["Music/new.wav"];
  ls [".tsync-ext"];
  stage "gone.txt" "made again";
  ls ["--deleted"];
  ls [".."];
  ls ["./.tsync-ext"];
  ls ["Music/.."];
  Fs.rm_rf root
