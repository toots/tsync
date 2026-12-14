(* Bigstrings held live stand for a busy process's malloc'd buffers: memory
   outside the heap that no compaction gives back. They are only ever added, as
   allocators differ in when a freed one leaves the process's count. *)

open Tsync_core

let mib n = n * 1024 * 1024
let held = ref []

let pass n =
  let b = Bigarray.(Array1.create char c_layout (mib 24)) in
  Bigarray.Array1.fill b 'x';
  held := b :: !held;
  let before = (Gc.quick_stat ()).compactions in
  Usage.release_if_fragmented ();
  Printf.printf "pass %d, 24 MiB more buffers: %s\n" n
    (if (Gc.quick_stat ()).compactions > before then "compacts" else "keeps")

let () =
  Usage.release ();
  for n = 1 to 7 do
    pass n
  done
