(* Stat_memo: an entry younger than the clock's grain is read every time, an
   aged one once while its stamp stands, and the budget keeps what it holds. *)

open Tsync_core
open Tsync_checkout

let () =
  let dir = Filename.temp_dir "tsync-stat-memo" "" in
  let a = Filename.concat dir "a" and b = Filename.concat dir "b" in
  Fs.replace a "1";
  Fs.replace b "2";
  let memo = Stat_memo.create ~budget:1 ~root:dir () in
  let reads = ref 0 in
  let get p =
    Stat_memo.find_or_read memo p (Unix.LargeFile.lstat p) (fun () ->
        incr reads;
        Option.get (Fs.read_file_opt p))
  in
  let show label v = Printf.printf "%s: %s, %d reads\n" label v !reads in
  show "a, fresh" (get a);
  show "a, fresh again" (get a);
  Unix.sleepf 2.2;
  show "a, aged" (get a);
  show "a, aged again" (get a);
  show "b, over the budget" (get b);
  show "b, over the budget again" (get b);
  Fs.replace a "3";
  show "a, replaced" (get a);
  Unix.sleepf 2.2;
  show "b, with a's place freed" (get b);
  show "b, again" (get b);
  Fs.rm_rf dir
