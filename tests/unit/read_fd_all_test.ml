(* Fs.read_fd_all sizes its buffer by the file's length: whatever that length
   says, it reads the whole content. Linux gives a pipe a length of 0. *)

open Tsync_core

let dir =
  Filename.concat
    (Filename.get_temp_dir_name ())
    (Printf.sprintf "tsync-read-all-%d" (Unix.getpid ()))

let file name content =
  let p = Filename.concat dir name in
  Out_channel.with_open_bin p (fun oc -> output_string oc content);
  p

let check label content read =
  Printf.printf "%-28s %b\n" label (read () = content)

let () =
  Fs.rm_rf dir;
  Unix.mkdir dir 0o700;
  let big = String.init 200_000 (fun i -> Char.chr (i mod 251)) in
  List.iter
    (fun (label, content) ->
      let p = file label content in
      check label content (fun () -> Fs.read_file p))
    [
      ("a 200,000-byte file", big);
      ("an empty file", "");
      ("a 3-byte file", "abc");
    ];
  let r, w = Unix.pipe () in
  let piped = String.make 5000 'x' in
  ignore (Unix.write_substring w piped 0 (String.length piped));
  Unix.close w;
  check "a pipe" piped (fun () -> Fs.read_fd_all r);
  Unix.close r;
  Fs.rm_rf dir
