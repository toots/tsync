(* The file-id index (04 §2.3) as a table and as a mapped base file:
   [fid_index_bench.exe <dir> [entries]]. *)
open Tsync_core
module Fid_index = Tsync_checkout.Fid_index

let time f =
  let t0 = Unix.gettimeofday () in
  let r = f () in
  (r, (Unix.gettimeofday () -. t0) *. 1000.)

let mib words = float_of_int (words * 8) /. 1048576.

let path i =
  Printf.sprintf
    "area-%02d/project-%03d/a folder with a fairly long name %04d/section \
     %02d/document number %07d.txt"
    (i mod 20) (i mod 400) (i mod 3000) (i mod 7) i

let () =
  let dir = Sys.argv.(1) in
  let n =
    if Array.length Sys.argv > 2 then int_of_string Sys.argv.(2) else 300_000
  in
  let table = Hashtbl.create 4096 in
  let ids =
    Array.init n (fun i ->
        let id = Ids.token () in
        Hashtbl.replace table id (path i);
        id)
  in
  let probes = Array.init 100_000 (fun i -> ids.(i * 7919 mod n)) in
  let lookups find =
    snd
      (time (fun () -> Array.iter (fun id -> assert (find id <> None)) probes))
  in
  Printf.printf "entries %d\n" n;
  Printf.printf "table: %.1f MiB, 100k lookups %.1f ms\n"
    (mib (Obj.reachable_words (Obj.repr table)))
    (lookups (Hashtbl.find_opt table));
  let file = Filename.concat dir "file-ids-index" in
  let (), written =
    time (fun () ->
        let t = Fid_index.create () in
        Hashtbl.iter (Fid_index.set t) table;
        Fid_index.write t file)
  in
  let t, mapped = time (fun () -> Option.get (Fid_index.map file)) in
  Printf.printf "base file: %.1f MiB, written in %.0f ms, mapped in %.2f ms\n"
    (float_of_int (Unix.stat file).st_size /. 1048576.)
    written mapped;
  Printf.printf "mapped: %.3f MiB in the heap, 100k lookups %.1f ms\n"
    (mib (Obj.reachable_words (Obj.repr t)))
    (lookups (Fid_index.find t));
  let (), moved =
    time (fun () ->
        Fid_index.move_subtree t ~src:"area-03/project-003"
          ~dst:(Some "area-03/renamed"))
  in
  Printf.printf "folder move: %.0f ms, %d changes, %.2f MiB in the heap\n" moved
    (Fid_index.changes t)
    (mib (Obj.reachable_words (Obj.repr t)));
  let (), rewritten = time (fun () -> Fid_index.write t file) in
  Printf.printf "rewrite: %.0f ms\n" rewritten;
  for i = 0 to 4095 do
    Fid_index.set t (Ids.token ()) (path i)
  done;
  Printf.printf "4096 changes: %.2f MiB in the heap\n"
    (mib (Obj.reachable_words (Obj.repr t)))
