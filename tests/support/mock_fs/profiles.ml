(* Filesystem profiles for the mock: the real filesystems tsync runs on, then
   synthetic ones that push each rule further. *)

open Mock

let eilseq = Tsync_core.Fail.eilseq
let nfd s = Uunf_string.normalize_utf_8 `NFD s

let recode ?(malformed = Fun.id) f s =
  let b = Buffer.create (String.length s) in
  Uutf.String.fold_utf_8
    (fun () _ -> function
      | `Uchar u -> List.iter (Uutf.Buffer.add_utf_8 b) (f u)
      | `Malformed m -> Buffer.add_string b (malformed m))
    () s;
  Buffer.contents b

let code_points s =
  Uutf.String.fold_utf_8
    (fun acc _ -> function
      | `Uchar u -> Uchar.to_int u :: acc | `Malformed _ -> acc)
    [] s

let casefold =
  recode (fun u ->
      match Uucp.Case.Fold.fold u with `Self -> [u] | `Uchars l -> l)

let utf16_units s =
  Uutf.String.fold_utf_8
    (fun n _ -> function
      | `Uchar u -> n + if Uchar.to_int u > 0xFFFF then 2 else 1
      | `Malformed _ -> n + 1)
    0 s

let longer limit n = if n > limit then Some Unix.ENAMETOOLONG else None
let utf8 s = String.is_valid_utf_8 s
let bytes_over limit s = longer limit (String.length s)
let id x = x
let plain ~dir:_ x = x

let profile ?(slot = plain) ?(store = id) ?(list = id)
    ?(refuse = fun ~dir:_ _ -> None) ?(rename_excl = true) ?fs_type
    ?(keeps_spelling = false) name =
  let fs_type = Option.value fs_type ~default:name in
  { name; slot; store; refuse; list; rename_excl; fs_type; keeps_spelling }

let ext4 = profile "ext4" ~refuse:(fun ~dir:_ n -> bytes_over 255 n)

(* Every folder whose stored name starts with "c" is case- and
   normalisation-insensitive, the rest are not. *)
let casefold_dir dir =
  let leaf = Filename.basename dir in
  String.length leaf > 0 && leaf.[0] = 'c'

let ext4_casefold =
  profile "ext4-casefold"
    ~slot:(fun ~dir n -> if casefold_dir dir then casefold (nfd n) else n)
    ~refuse:(fun ~dir n ->
      if casefold_dir dir && not (utf8 n) then Some Unix.EINVAL
      else bytes_over 255 n)

let apfs_refuse ~dir:_ n =
  if not (utf8 n) then Some eilseq else bytes_over 255 n

let apfs =
  profile "apfs" ~fs_type:"apfs" ~keeps_spelling:true
    ~slot:(fun ~dir:_ n -> casefold (nfd n))
    ~refuse:apfs_refuse

let apfs_cs =
  profile "apfs-cs" ~fs_type:"apfs" ~keeps_spelling:true
    ~slot:(fun ~dir:_ n -> nfd n)
    ~refuse:apfs_refuse

let hfs =
  profile "hfs+"
    ~slot:(fun ~dir:_ n -> casefold (nfd n))
    ~store:nfd
    ~refuse:(fun ~dir:_ n ->
      if not (utf8 n) then Some eilseq else longer 255 (utf16_units n))

let windows_reserved n =
  let stem =
    String.uppercase_ascii
      (match String.index_opt n '.' with
        | Some i -> String.sub n 0 i
        | None -> n)
  in
  List.mem stem ["CON"; "PRN"; "AUX"; "NUL"]
  || String.length stem = 4
     && (String.sub stem 0 3 = "COM" || String.sub stem 0 3 = "LPT")
     && stem.[3] >= '1'
     && stem.[3] <= '9'

let ntfs =
  profile "ntfs"
    ~slot:(fun ~dir:_ n -> casefold n)
    ~refuse:(fun ~dir:_ n ->
      let last = n.[String.length n - 1] in
      if not (utf8 n) then Some eilseq
      else if
        String.exists
          (fun c -> Char.code c < 0x20 || String.contains "<>:\"\\|?*" c)
          n
        || last = ' ' || last = '.' || windows_reserved n
      then Some Unix.EINVAL
      else longer 255 (utf16_units n))

let real = [ext4; ext4_casefold; apfs; apfs_cs; hfs; ntfs]

let vowels =
  let strip n =
    String.concat ""
      (List.map (String.make 1)
         (List.filter
            (fun c -> not (String.contains "aeiou" c))
            (List.of_seq (String.to_seq (String.lowercase_ascii n)))))
  in
  profile "vowels-ignored" ~slot:(fun ~dir:_ n -> strip n)

let short = profile "40-bytes" ~refuse:(fun ~dir:_ n -> bytes_over 40 n)

(* Every name of a folder is one name, tsync's own and the mount root's
   excepted. *)
let one_slot =
  profile "one-slot" ~slot:(fun ~dir n ->
      if dir = "" || Tsync_core.Names.has_sentinel n then n else "")

let utf8_strict =
  profile "utf8-strict" ~refuse:(fun ~dir:_ n ->
      if utf8 n then None else Some eilseq)

let ascii =
  profile "ascii-only" ~refuse:(fun ~dir:_ n ->
      if String.exists (fun c -> Char.code c >= 0x80) n then Some eilseq
      else None)

(* Valid UTF-8 within Latin-1, as single bytes; anything else as it is. *)
let to_latin1 n =
  if utf8 n && List.for_all (fun c -> c <= 0xFF) (code_points n) then
    String.of_seq (List.to_seq (List.rev_map Char.chr (code_points n)))
  else n

let latin1 =
  profile "latin1" ~store:to_latin1 ~refuse:(fun ~dir:_ n ->
      if utf8 n && List.exists (fun c -> c > 0xFF) (code_points n) then
        Some eilseq
      else None)

let utf16_short =
  profile "40-utf16-units" ~refuse:(fun ~dir:_ n -> longer 40 (utf16_units n))

let lossy =
  profile "lossy-utf8"
    ~store:(recode ~malformed:(fun _ -> "\xef\xbf\xbd") (fun u -> [u]))

let best_fit =
  let strip_marks =
    recode (fun u ->
        let c = Uchar.to_int u in
        if c >= 0x300 && c <= 0x36F then [] else [u])
  in
  profile "best-fit" ~store:(fun n -> if utf8 n then strip_marks (nfd n) else n)

let remap_colon =
  profile "colon-remap" ~store:(fun n ->
      String.concat "\xef\x80\xba" (String.split_on_char ':' n))

(* A code-page mount: it lists names in Latin-1 and opens them by either
   spelling. *)
let lists_latin1 =
  profile "lists-latin1" ~slot:(fun ~dir:_ n -> to_latin1 n) ~list:to_latin1

(* NFS, CIFS and some FUSE filesystems have no rename that refuses to
   replace. *)
let no_rename_excl =
  profile "no-rename-excl" ~rename_excl:false ~refuse:(fun ~dir:_ n ->
      bytes_over 255 n)

let synthetic =
  [
    no_rename_excl;
    vowels;
    short;
    one_slot;
    utf8_strict;
    ascii;
    latin1;
    utf16_short;
    lossy;
    best_fit;
    remap_colon;
    lists_latin1;
  ]
