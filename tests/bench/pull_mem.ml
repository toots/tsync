(* pull_mem DIR fill N | DIR pull: the heap a lazy client's first pull of a
   folder of N files takes (publication §4.11, a pull by state), and a pass
   over it once followed by the log. Fill once, then pull in a fresh process. *)

open Tsync_core
open Tsync_store
open Tsync_sync

let d = Domain_name.v "docs"
let folder = "Camera Uploads/2019"

let client root ?(lazy_tree = false) name : (module Engine.S) =
  let data_dir = Filename.concat root (name ^ "/data") in
  let store = Local.create ~name:"main" (Filename.concat root "store") in
  let composite =
    Composite.create ~domain:d ~data_dir ~owner:true ~poke:ignore
      ~knowledge:{ is_index = (fun _ -> false); is_log = (fun _ -> false) }
      [{ name = "main"; role = Main; store }]
  in
  let module C = struct
    let domain = d
    let store = Composite.store composite
    let composite = composite
    let versioning = false
    let chunk_size_config = Some 4
    let max_downloads = 4
    let max_chunk_buffers = 4
    let cache_root = Filename.concat root (name ^ "/cache")
    let data_dir = data_dir
    let client_uuid = Tsync_checkout.Identity.client_uuid data_dir
    let client_name = name
    let cache_chunk_size = 8
    let max_cache = None
    let max_uploads = 1
    let read_only = false
    let symlinks = `Keep
    let lazy_tree = lazy_tree
    let projects_all = false
    let settings _ = (Tuning.default, symlinks)
  end in
  let e = (module Engine.Make (C) : Engine.S) in
  let (module E) = e in
  E.start ~background:false ();
  e

let fill root n =
  Fs.rm_rf root;
  Rt.run_sync (fun () ->
      let (module A) = client root "A" in
      A.mkdir "Camera Uploads" ~exclusive:false;
      A.mkdir folder ~exclusive:false;
      for i = 1 to n do
        let path = Printf.sprintf "%s/IMG_%05d.jpg" folder i in
        A.create path ~exclusive:false;
        A.write path ~off:0
          (Bigstring.of_string (Printf.sprintf "photo %08d" i));
        A.close path
      done;
      A.drain ~grace:60. ())

(* The peak private memory while [f] runs, sampled every 10 ms. *)
let peak_of f =
  let start = (Usage.sample ()).private_ in
  let peak = Atomic.make start and stop = Atomic.make false in
  Rt.spawn (fun () ->
      while not (Atomic.get stop) do
        let u = (Usage.sample ()).private_ in
        if u > Atomic.get peak then Atomic.set peak u;
        Rt.sleep 0.01
      done);
  let t = Unix.gettimeofday () in
  let r = f () in
  Atomic.set stop true;
  let mib n = float_of_int n /. 1048576. in
  Printf.printf "  %.2f s, private %.1f MiB, peak %.1f MiB (+%.1f)\n"
    (Unix.gettimeofday () -. t)
    (mib start)
    (mib (Atomic.get peak))
    (mib (Atomic.get peak - start));
  r

let pull root =
  Fs.rm_rf (Filename.concat root "B");
  (* memory.md §M.5: the capped host's bounds. *)
  Rt.configure ~workers:1 ~max_blocking:4 ();
  Usage.set_release_growth 1048576;
  Rt.run_sync (fun () ->
      let (module B) = client root ~lazy_tree:true "B" in
      ignore (B.pull "");
      ignore (B.pull "Camera Uploads");
      Printf.printf "pull by state\n";
      ignore (peak_of (fun () -> B.pull folder));
      Printf.printf "pass followed by the log\n";
      let pass =
        peak_of (fun () ->
            B.pull_pass ~stop:(fun () -> false) ~fresh:(fun _ -> false) ())
      in
      Printf.printf "  held %d, entries %d\n" pass.held pass.entries;
      Gc.compact ();
      let u = Usage.sample () in
      Printf.printf "after compaction: private %.1f MiB, live heap %.1f MiB\n"
        (float_of_int u.private_ /. 1048576.)
        (float_of_int ((Gc.stat ()).live_words * 8) /. 1048576.))

let () =
  match Array.to_list Sys.argv with
    | [_; root; "fill"; n] -> fill root (int_of_string n)
    | [_; root; "pull"] -> pull root
    | _ -> prerr_endline "pull_mem DIR fill N | DIR pull"
