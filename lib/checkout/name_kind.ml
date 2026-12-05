(* 01 §2.8: what a filesystem's spelling of a name says of the name. *)

open Tsync_core

type t = Exact | Preserving | Unknown

let to_string = function
  | Exact -> "exact"
  | Preserving -> "preserving"
  | Unknown -> "unknown"

let of_string = function
  | "exact" -> Some Exact
  | "preserving" -> Some Preserving
  | "unknown" -> Some Unknown
  | _ -> None

let of_type = function
  | "ext4" | "xfs" | "btrfs" | "f2fs" | "tmpfs" -> Exact
  | "apfs" | "ntfs" -> Preserving
  | _ -> Unknown

let nfc = "A\xc3\xa9"
let nfd = "Ae\xcc\x81"
let lower = "a\xc3\xa9"

let behaves dir = function
  | Exact ->
      let at n = Filename.concat dir n in
      Fs.mkdir_p ~durable:false (at nfc);
      Fs.lstat_opt (at nfc) <> None
      && Fs.lstat_opt (at lower) = None
      && Fs.lstat_opt (at nfd) = None
  | Preserving ->
      let at n = Filename.concat dir n in
      let spelled n = Fs.stored_name (at n) = Some n in
      Fs.mkdir_p ~durable:false (at nfc);
      spelled nfc
      && (Fs.rename (at nfc) (at nfd);
          spelled nfd)
      &&
      (Fs.rename (at nfd) (at lower);
       spelled lower)
  | Unknown -> true

let detect root =
  match Option.map of_type (Fs.fs_type root) with
    | None | Some Unknown -> Unknown
    | Some kind -> (
        Fs.mkdir_p ~durable:false root;
        let dir = Fs.temp_in root in
        match
          Fun.protect
            ~finally:(fun () -> Fs.rm_rf dir)
            (fun () -> behaves dir kind)
        with
          | true -> kind
          | false | (exception _) -> Unknown)
