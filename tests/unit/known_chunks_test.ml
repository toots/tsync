(* 02 §4.1: the sorted file of chunk keys behind the manifest index. *)
open Tsync_core

let show fmt = Printf.printf (fmt ^^ "\n")
let hashed n = Chunk_key.of_body (string_of_int n)
let hex high low = Chunk_key.v (Printf.sprintf "%016Lx-%016Lx" high low)

let () =
  let dir =
    Filename.concat
      (Filename.get_temp_dir_name ())
      (Printf.sprintf "tsync-known-chunks-%d" (Unix.getpid ()))
  in
  Fs.rm_rf dir;
  Fs.mkdir_p dir;
  let empty = Known_chunks.build ~dir ignore in
  show "empty: %d keys, holds one: %b"
    (Known_chunks.cardinal empty)
    (Known_chunks.mem empty (hashed 0));
  let count = 100_000 in
  (* The first and last prefixes, and keys apart by their last bit alone. *)
  let edges =
    [
      hex 0L 0L;
      hex (-1L) (-1L);
      hex 0x1234_0000_0000_0000L 1L;
      hex 0x1234_0000_0000_0000L 2L;
    ]
  in
  let known =
    Known_chunks.build ~dir (fun add ->
        List.iter add edges;
        for i = 0 to count - 1 do
          add (hashed i);
          if i mod 3 = 0 then add (hashed i)
        done)
  in
  let held from =
    let n = ref 0 in
    for i = from to from + count - 1 do
      if Known_chunks.mem known (hashed i) then incr n
    done;
    !n
  in
  show "distinct keys: %d" (Known_chunks.cardinal known);
  show "found among the %d added: %d" count (held 0);
  show "found among %d others: %d" count (held count);
  show "edges found: %b" (List.for_all (Known_chunks.mem known) edges);
  show "neighbours of the edges found: %b"
    (List.exists (Known_chunks.mem known)
       [hex 0L 1L; hex (-1L) (-2L); hex 0x1234_0000_0000_0000L 3L]);
  (match Known_chunks.build ~dir (fun _ -> failwith "walk") with
    | _ -> show "a failed walk built a set"
    | exception Failure e -> show "a failed walk fails the build: %s" e);
  show "files left: %d" (List.length (Fs.readdir dir));
  Fs.rm_rf dir
