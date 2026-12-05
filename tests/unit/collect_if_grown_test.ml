(* Finalisers observe the collection, since macOS keeps freed large blocks
   resident and the footprint would not show it. *)

open Tsync_core

let freed = Atomic.make 0

let[@inline never] burst n =
  for _ = 1 to n do
    let body = Bigstring.create (8 * 1024 * 1024) in
    Bigarray.Array1.fill body 'x';
    Gc.finalise (fun _ -> Atomic.incr freed) body
  done

let majors () = (Gc.quick_stat ()).major_collections

let () =
  Usage.collect_if_grown ();
  burst 1;
  Usage.collect_if_grown ();
  Printf.printf "8 MiB outside the heap is left alone: %b\n"
    (Atomic.get freed = 0);
  burst 4;
  Usage.collect_if_grown ();
  Printf.printf "a burst's bodies are freed: %b\n" (Atomic.get freed = 5);
  let before = majors () in
  Usage.collect_if_grown ();
  Printf.printf "an idle process is not collected again: %b\n"
    (majors () = before)
