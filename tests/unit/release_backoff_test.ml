(* Bigstrings held live stand for a busy process's malloc'd buffers: memory
   outside the heap that no compaction gives back. They are only ever added, as
   allocators differ in when a freed one leaves the process's count. *)

open Tsync_core

let mib n = n * 1024 * 1024
let held = ref []

let hold size =
  let b = Bigarray.(Array1.create char c_layout (mib size)) in
  Bigarray.Array1.fill b 'x';
  held := b :: !held

let pass name =
  let before = (Gc.quick_stat ()).compactions in
  Usage.release_if_fragmented ();
  Printf.printf "%s: %s\n" name
    (if (Gc.quick_stat ()).compactions > before then "compacts" else "keeps")

let grow name size =
  hold size;
  pass (name ^ ", still growing");
  pass (name ^ ", settled")

let () =
  Usage.release ();
  grow "24 MiB of buffers, past the 16 MiB trigger" 24;
  grow "24 MiB more, under the trigger the futile compaction doubled" 24;
  grow "40 MiB more, past the doubled trigger" 40;
  grow "40 MiB more, under the trigger doubled again" 40
