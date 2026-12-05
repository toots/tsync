(* 03 §3.3's requirement that a page costs memory in proportion to the page:
   the OCaml heap's peak while reading the head and a short page at the end of
   a large shard. The log is written a line at a time so the fill itself never
   raises the peak. *)

open Tsync_core
open Tsync_sync

let lines = 20_000

let key i =
  Feed_key.make ~ms:(Int64.add 1_700_000_000_000L (Int64.of_int i)) ~client:"c1"

let fill dir =
  Fs.mkdir_p dir;
  Out_channel.with_open_bin (Filename.concat dir "2026-12.log") (fun oc ->
      for i = 1 to lines do
        let op =
          Op.Put
            { path = Printf.sprintf "Camera Uploads/IMG_%05d.HEIC" i; size = i }
        in
        Printf.fprintf oc "\n%s\t%s"
          (Feed_key.to_string (key i))
          (Yojson.Safe.to_string (`List [Op.to_json op]))
      done)

let peak_mib f =
  Gc.compact ();
  let before = (Gc.quick_stat ()).top_heap_words in
  let r = f () in
  let grown = (Gc.quick_stat ()).top_heap_words - before in
  (r, float_of_int (grown * (Sys.word_size / 8)) /. 1048576.)

(* One read per process: the heap's top never comes down, so a first read's
   peak would hide the second's. *)
let () =
  let dir =
    Filename.concat
      (Filename.get_temp_dir_name ())
      (Printf.sprintf "applied-page-mem-%d" (Unix.getpid ()))
  in
  fill dir;
  let a = Applied.open_ dir in
  (match Sys.argv with
    | [| _; "head" |] ->
        let (), peak = peak_mib (fun () -> Applied.load a) in
        Printf.printf "head: %s, heap peak under 2 MiB: %b\n"
          (Option.fold ~none:"none" ~some:Feed_key.to_string (Applied.head a))
          (peak < 2.);
        Printf.eprintf "head peak %.1f MiB\n" peak
    | _ -> (
        let page, peak =
          peak_mib (fun () -> Applied.since a (Some (key (lines - 111))) 512)
        in
        Printf.eprintf "page peak %.1f MiB\n" peak;
        match page with
          | `Page p ->
              Printf.printf
                "page: %d entries, more %b, heap peak under 2 MiB: %b\n"
                (List.length p.entries) p.more (peak < 2.)
          | `Stale -> print_endline "page: stale"));
  Fs.rm_rf dir
