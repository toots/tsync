(* applied_mem DIR fill N | DIR page N K: the memory of reading the applied log
   (03 §2.9) at the end of an N-line month shard, as a camera backup leaves it:
   the head at start, then the feed page of the last K lines. Fill once, then
   read in a fresh process. *)

open Tsync_core
open Tsync_sync

let dir root = Filename.concat root "applied"
let key_ms = 1_700_000_000_000L
let key i = Feed_key.make ~ms:(Int64.add key_ms (Int64.of_int i)) ~client:"c1"

(* Written directly in the record format: notes made durable one by one would
   take minutes. *)
let fill root n =
  Fs.rm_rf root;
  Fs.mkdir_p (dir root);
  let b = Buffer.create (n * 160) in
  for i = 1 to n do
    let path = Printf.sprintf "Camera Uploads/2026/IMG_%05d.HEIC" i in
    let op =
      match Op.to_json (Op.Put { path; size = 2_000_000 + i }) with
        | `Assoc f -> `Assoc (f @ [("fid", `String (Printf.sprintf "%032x" i))])
        | j -> j
    in
    Buffer.add_string b
      ("\n"
      ^ Feed_key.to_string (key i)
      ^ "\t"
      ^ Yojson.Safe.to_string (`List [op]))
  done;
  Fs.replace (Filename.concat (dir root) "2026-12.log") (Buffer.contents b)

(* The peak private memory while [f] runs, sampled every millisecond by a
   domain of its own, which runs whether or not [f] yields. *)
let peak_of label f =
  Gc.compact ();
  let start = (Usage.sample ()).private_ in
  let peak = Atomic.make start and stop = Atomic.make false in
  let sampler =
    Domain.spawn (fun () ->
        while not (Atomic.get stop) do
          let u = (Usage.sample ()).private_ in
          if u > Atomic.get peak then Atomic.set peak u;
          Unix.sleepf 0.001
        done)
  in
  let t = Unix.gettimeofday () in
  let r = f () in
  Atomic.set stop true;
  Domain.join sampler;
  let u = (Usage.sample ()).private_ in
  if u > Atomic.get peak then Atomic.set peak u;
  let mib n = float_of_int n /. 1048576. in
  Printf.printf "%s: %.0f ms, peak +%.1f MiB\n" label
    ((Unix.gettimeofday () -. t) *. 1000.)
    (mib (Atomic.get peak - start));
  r

let page root n k =
  let a = Applied.open_ (dir root) in
  peak_of "head" (fun () -> Applied.load a);
  match
    peak_of (Printf.sprintf "page of %d" k) (fun () ->
        Applied.since a (Some (key (n - k))) 512)
  with
    | `Page p ->
        Printf.printf "  %d entries, more %b\n" (List.length p.entries) p.more
    | `Stale -> print_endline "  stale"

let () =
  match Array.to_list Sys.argv with
    | [_; root; "fill"; n] -> fill root (int_of_string n)
    | [_; root; "page"; n; k] -> page root (int_of_string n) (int_of_string k)
    | _ -> prerr_endline "applied_mem DIR fill N | DIR page N K"
