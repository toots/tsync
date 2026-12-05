(* 04 §2.3: the file-id index's base file and the changes held over it. *)
open Tsync_core
module Fid_index = Tsync_checkout.Fid_index

let id n = Printf.sprintf "%032d" n
let ids = List.init 6 id

let show label t =
  Printf.printf "%s (%d changes)\n" label (Fid_index.changes t);
  List.iter
    (fun i ->
      Printf.printf "  %s -> %s\n" i
        (Option.value ~default:"-" (Fid_index.find t i)))
    ids

let () =
  let dir =
    Filename.concat
      (Filename.get_temp_dir_name ())
      (Printf.sprintf "tsync-fid-index-%d" (Unix.getpid ()))
  in
  Fs.rm_rf dir;
  Fs.mkdir_p dir;
  let file = Filename.concat dir "file-ids-index" in
  let t = Fid_index.create () in
  Fid_index.set t (id 3) "docs/b.txt";
  Fid_index.set t (id 1) "docs/a.txt";
  Fid_index.set t (id 2) "docs/sub/c.txt";
  Fid_index.set t (id 5) "top.txt";
  Fid_index.set t "short" "ignored.txt";
  Fid_index.write t file;
  let t = Option.get (Fid_index.map file) in
  show "== the mapped base" t;
  Fid_index.set t (id 4) "docs/sub/d.txt";
  Fid_index.remove t (id 5) ~path:"other.txt";
  Fid_index.remove t (id 3) ~path:"docs/b.txt";
  Fid_index.move_subtree t ~src:"docs/sub" ~dst:(Some "moved");
  show "== changes over it" t;
  Fid_index.move_subtree t ~src:"moved" ~dst:None;
  show "== a removed folder" t;
  Fid_index.write t file;
  show "== rewritten and mapped again" (Option.get (Fid_index.map file));
  let base = In_channel.with_open_bin file In_channel.input_all in
  let maps label content =
    Out_channel.with_open_bin file (fun oc -> output_string oc content);
    Printf.printf "== %s maps: %b\n" label (Fid_index.map file <> None)
  in
  maps "a path cut short" (String.sub base 0 (String.length base - 1));
  maps "a count past the end"
    (String.sub base 0 8 ^ String.make 7 '\255' ^ "\127"
    ^ String.sub base 16 (String.length base - 16));
  Out_channel.with_open_bin file (fun oc -> output_string oc "file-id path\000");
  Printf.printf "== a file of another format maps: %b\n"
    (Fid_index.map file <> None);
  Fs.rm_rf dir
