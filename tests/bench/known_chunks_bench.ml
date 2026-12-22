(* The manifest index (02 §4.1) of a real mirror, which is only read:
   [known_chunks_bench.exe <cache root> <domain> <scratch dir>]. *)
open Tsync_core
module Mirror = Tsync_checkout.Mirror

let time f =
  let start = Unix.gettimeofday () in
  let r = f () in
  (r, Unix.gettimeofday () -. start)

let mib words = float_of_int (words * 8) /. 1048576.

let () =
  let mirror =
    Mirror.create ~cache_root:Sys.argv.(1) (Domain_name.v Sys.argv.(2))
  and dir = Sys.argv.(3) in
  let heap () = (Gc.quick_stat ()).heap_words in
  Gc.compact ();
  let before = heap () in
  let index, built =
    time (fun () -> Known_chunks.build ~dir (Mirror.iter_chunks mirror))
  in
  Printf.printf "walk and build: %.1f s, %d chunks, heap peak %.1f MiB more\n%!"
    built
    (Known_chunks.cardinal index)
    (mib ((Gc.quick_stat ()).top_heap_words - before));
  let set = Chunk_set.create () in
  Mirror.iter_chunks mirror (Chunk_set.add set);
  let keys = Array.of_list (Chunk_set.elements set) in
  let count = Array.length keys in
  assert (count > 0 && Known_chunks.cardinal index = count);
  let probes = Array.init 1_000_000 (fun i -> keys.(i * 7919 mod count)) in
  let absent =
    Array.init 100_000 (fun i -> Chunk_key.of_body (string_of_int i))
  in
  Array.iter
    (fun ck -> assert (Known_chunks.mem index ck = Chunk_set.mem set ck))
    absent;
  let lookups mem probes =
    let found, seconds =
      time (fun () ->
          Array.fold_left (fun n ck -> if mem ck then n + 1 else n) 0 probes)
    in
    Printf.sprintf "%d of %d found, %.2f us each" found (Array.length probes)
      (seconds *. 1e6 /. float_of_int (Array.length probes))
  in
  Printf.printf "mapped: %.3f MiB in the heap; %s; absent keys: %s\n"
    (mib (Obj.reachable_words (Obj.repr index)))
    (lookups (Known_chunks.mem index) probes)
    (lookups (Known_chunks.mem index) absent);
  Printf.printf "Chunk_set: %.1f MiB in the heap; %s\n"
    (mib (Obj.reachable_words (Obj.repr set)))
    (lookups (Chunk_set.mem set) probes)
