(* Pools a collection empties stay mapped until a compaction, uncounted by
   [heap_words] and [free_words]. *)

open Tsync_core

let mib n = n * 1024 * 1024

let outside () =
  let u = Usage.sample () in
  Option.value ~default:u.private_ u.anonymous - u.heap

let[@inline never] burst () =
  let cells = ref [] in
  for i = 1 to 2_000_000 do
    cells := (i, i) :: !cells
  done;
  ignore (Sys.opaque_identity !cells)

let () =
  Usage.release ();
  burst ();
  Gc.full_major ();
  let held = outside () in
  Printf.printf "emptied pools stay outside the heap: %b\n" (held > mib 64);
  Printf.printf "the heap's free space alone would not compact: %b\n"
    ((Gc.quick_stat ()).free_words * (Sys.word_size / 8) < mib 16);
  Usage.release_if_fragmented ();
  Usage.release_if_fragmented ();
  Printf.printf "a settled housekeeping pass gives them back: %b\n"
    (outside () < held - mib 64)
