(* The test filesystems (tests/support/mock_fs) through Fs: what each profile
   does with names, and the profile of the disk under this test agreeing with
   that disk. *)

open Tsync_core
open Mock_fs

let root = Filename.temp_dir "tsync-mock-fs" ""
let nfc = "caf\xc3\xa9"
let nfd = "cafe\xcc\x81"

let outcome f =
  match f () with
    | v -> v
    | exception Fail.E f -> "refused " ^ Fail.kind_name f.kind
    | exception Invalid_argument m -> "invalid " ^ m

let create dir name =
  outcome (fun () ->
      match Fs.create_if_absent (Filename.concat dir name) "x" with
        | `Created -> "created"
        | `Exists -> "exists")

let reaches dir name =
  match Fs.lstat_opt (Filename.concat dir name) with
    | Some _ -> "reaches"
    | None -> "absent"

let listed dir = String.concat "," (List.map String.escaped (Fs.readdir dir))

(* Each probe in a folder of its own, so no probe meets another's names; the
   names start with "c", which ext4-casefold folds, except the last one's. *)
let probes dir =
  let n = ref 0 in
  let fresh ?(prefix = "c") () =
    incr n;
    let d = Filename.concat dir (prefix ^ string_of_int !n) in
    Fs.mkdir_p d;
    d
  in
  let pair ?prefix a b =
    let d = fresh ?prefix () in
    let made = create d a in
    let found = reaches d b in
    let second = create d b in
    Printf.sprintf "%s %s; %s %s, then %s; listed %s" (String.escaped a) made
      (String.escaped b) found second (listed d)
  in
  let one name =
    let d = fresh () in
    let made = create d name in
    Printf.sprintf "%s: %s; listed %s" (String.escaped name) made (listed d)
  in
  let case_rename () =
    let d = fresh () in
    ignore (create d "notes");
    outcome (fun () ->
        Fs.rename (Filename.concat d "notes") (Filename.concat d "Notes");
        "case-only rename: listed " ^ listed d)
  in
  [
    pair "a" "A";
    pair nfc nfd;
    pair "test" "tst";
    pair "a:b" "a\xef\x80\xbab";
    one "caf\xe9";
    one "CON";
    one "trail.";
    one (String.make 13 'x');
    one
      "\xf0\x9f\x98\x80\xf0\x9f\x98\x80\xf0\x9f\x98\x80\xf0\x9f\x98\x80\xf0\x9f\x98\x80\xf0\x9f\x98\x80\xf0\x9f\x98\x80";
    case_rename ();
    pair ~prefix:"x" "a" "A";
  ]

let mounted profile =
  let at = Filename.concat root Mock.(profile.name) in
  Mock.mount profile ~at;
  Fs.mkdir_p at;
  probes at

let () =
  List.iter
    (fun (profile : Mock.profile) ->
      Printf.printf "== %s\n" profile.name;
      List.iter (Printf.printf "  %s\n") (mounted profile))
    (Profiles.real @ Profiles.synthetic);
  (* The double against the kernel: the profile of the disk under this test. *)
  let disk = Filename.concat root "disk" in
  Fs.mkdir_p disk;
  let expected = if Fs.is_macos then Profiles.apfs else Profiles.ext4 in
  let agree = probes disk = mounted { expected with name = "check" } in
  Printf.printf "the profile of the disk under this test agrees with it: %b\n"
    agree;
  Fs.rm_rf root
