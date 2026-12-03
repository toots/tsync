(* A write reads its staged manifest from disk a bounded number of times
   (04 §4.3), whatever names it records: one needing JSON escapes, and one the
   filesystem takes for another, which is refused as a name clash. *)

open Tsync_core
open Mock_fs
open Name_machines

let root = Filename.temp_dir "tsync-write-reads" ""
let reads = ref 0

let () =
  let domain = Filename.concat root "a/cache/docs" in
  Mock.mount Profiles.apfs ~at:(Filename.concat domain "manifests");
  let at = Filename.concat domain "staged/manifests" in
  let b = Mock.backend (Mock.create Profiles.apfs) ~at in
  Fs.mount ~at
    {
      b with
      read =
        (fun p ->
          incr reads;
          b.read p);
    }

let () =
  let ((module E) as a) =
    client ~fresh:false
      ~store_dir:(Filename.concat root "store")
      ~under:root Profiles.apfs "a"
  in
  Rt.run_sync (fun () ->
      start [("a", a)];
      let write_counted path off =
        reads := 0;
        let outcome =
          match E.write path ~off (Bigstring.of_string "0123") with
            | () -> "written"
            | exception Fail.E f -> "refused " ^ Fail.kind_name f.kind
        in
        p "%s at %d: %s, %d manifest reads\n" (String.escaped path) off outcome
          !reads
      in
      List.iter
        (fun path ->
          E.create path ~exclusive:false;
          List.iter (write_counted path) [0; 4; 8; 0])
        ["Notes.txt"; "q\"\\\xc3\xa9\x01.txt"];
      write_counted "notes.txt" 0;
      List.iter
        (fun path ->
          p "%s: %d bytes\n" (String.escaped path) (E.stat path).size)
        ["Notes.txt"; "q\"\\\xc3\xa9\x01.txt"];
      report_failures ())
