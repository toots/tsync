(* 01 §2.8: the kind of each filesystem profile, decided by its type and
   confirmed by the probe, which catches a type whose behaviour differs. *)

open Tsync_core
open Tsync_checkout
open Mock_fs

let kind_of profile =
  let at = "/name-kind-" ^ profile.Mock.name in
  Mock.mount profile ~at;
  Fun.protect
    ~finally:(fun () -> Fs.unmount ~at)
    (fun () -> Name_kind.to_string (Name_kind.detect at))

let liars =
  [
    Profiles.profile "apfs that stores NFD" ~fs_type:"apfs" ~store:Profiles.nfd
      ~slot:(fun ~dir:_ n -> Profiles.casefold (Profiles.nfd n));
    Profiles.profile "ext4 that folds case" ~fs_type:"ext4"
      ~slot:(fun ~dir:_ n -> Profiles.casefold n);
    Profiles.profile "ext4 that folds NFD" ~fs_type:"ext4"
      ~slot:(fun ~dir:_ n -> Profiles.nfd n);
  ]

let () =
  List.iter
    (fun p -> Printf.printf "%-22s %s\n" p.Mock.name (kind_of p))
    (Profiles.real @ Profiles.synthetic @ liars);
  let disk = Filename.get_temp_dir_name () in
  let expected : Name_kind.t =
    if Fs.is_macos then Preserving
    else
      Option.fold ~none:Name_kind.Unknown ~some:Name_kind.of_type
        (Fs.fs_type disk)
  in
  Printf.printf "the disk of this test has its platform's kind: %b\n"
    (Name_kind.detect disk = expected)
