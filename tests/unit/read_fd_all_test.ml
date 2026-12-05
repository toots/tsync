(* Linux gives a pipe a length of 0, and a Windows pipe holds 4096 bytes before
   a write blocks with no reader. *)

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
  let p = file "allocation" big in
  let before = Gc.allocated_bytes () in
  ignore (Sys.opaque_identity (Fs.read_file p));
  Printf.printf "%-28s %b\n" "a large file allocated once"
    (Gc.allocated_bytes () -. before < 1.2 *. float_of_int (String.length big));
  let r, w = Unix.pipe () in
  let piped = String.make 2000 'x' in
  ignore (Unix.write_substring w piped 0 (String.length piped));
  Unix.close w;
  check "a pipe" piped (fun () -> Fs.read_fd_all r);
  Unix.close r;
  Fs.rm_rf dir
