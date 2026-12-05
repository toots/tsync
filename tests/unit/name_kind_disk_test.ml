(* 01 §2.8 on the disk the test runs on: the platform's own filesystem is
   detected as its kind, which on Windows checks the NTFS stubs. *)

open Tsync_core
open Tsync_checkout

let () =
  let disk = Filename.get_temp_dir_name () in
  let expected : Name_kind.t =
    if Fs.is_macos || Sys.win32 then Preserving
    else
      Option.fold ~none:Name_kind.Unknown ~some:Name_kind.of_type
        (Fs.fs_type disk)
  in
  let kind = Name_kind.detect disk in
  if kind <> expected then
    Printf.printf "detected %s, type %s\n" (Name_kind.to_string kind)
      (Option.value ~default:"none" (Fs.fs_type disk));
  Printf.printf "the disk of this test has its platform's kind: %b\n"
    (kind = expected)
