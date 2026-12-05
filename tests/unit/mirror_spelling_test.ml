(* 01 §2.8 on a known filesystem: a tree is taken at its spelling once a walk
   has matched every entry's spelling to its record, writes keep them matched,
   and lookups then remember nothing. *)

open Tsync_core
open Tsync_checkout
open Mock_fs

let d = Domain_name.v "docs"
let p fmt = Printf.printf fmt
let link name = Manifest.symlink ~name ~times:{ Fs.mtime = 0; created = 0 } "t"
let id s = Option.get (Folder_id.of_string s)

let mounted profile name f =
  let at = "/spelling-" ^ name in
  Mock.mount profile ~at;
  Fun.protect ~finally:(fun () -> Fs.unmount ~at) (fun () -> f at)

let manifests at = Filename.concat at "docs/manifests"
let spelling at rel = Fs.stored_name (Filename.concat (manifests at) rel)
let show = function Some s -> s | None -> "nothing"

let kind m rel =
  match Mirror.kind m rel with
    | `Dir -> "folder"
    | `File -> "file"
    | `Absent -> "absent"

let record at =
  show (Fs.read_file_opt (Filename.concat at "docs/names-checked"))

(* Entries spelled otherwise than their records, as a replacing rename made
   them before tsync knew the filesystem. *)
let respelled profile name ~file ~folder =
  mounted profile name (fun at ->
      let old = Mirror.create ~kind:Unknown ~cache_root:at d in
      Mirror.write_file old (fst file) (link (fst file));
      ignore (Mirror.record_folder old (fst folder) (id "3f2a9c1b7d4e-1"));
      let m = manifests at in
      List.iter
        (fun (a, b) -> Fs.rename (Filename.concat m a) (Filename.concat m b))
        [file; folder];
      let t = Mirror.create ~cache_root:at d in
      p "== %s, %s and %s spelled %s and %s\n" name (fst file) (fst folder)
        (snd file) (snd folder);
      p "  names: %s\n" (String.concat ", " (Mirror.names t ""));
      List.iter
        (fun r -> p "  %s: %s\n" r (kind t r))
        [fst file; snd file; fst folder; snd folder];
      p "  spelled now: %s, %s\n"
        (show (spelling at (fst file)))
        (show (spelling at (fst folder)));
      p "  record: %s\n" (record at))

let () =
  respelled Profiles.apfs "apfs"
    ~file:("X Of Y.txt", "x of y.txt")
    ~folder:("Photos", "photos");
  respelled Profiles.ext4 "ext4" ~file:("a.txt", "b.txt")
    ~folder:("Photos", "Pictures")

(* A name the mirror escapes sits at its handle, which is never its spelling. *)
let () =
  mounted Profiles.ext4 "handle" (fun at ->
      let old = Mirror.create ~kind:Unknown ~cache_root:at d in
      Mirror.write_file old "Meeting 12:30.txt" (link "Meeting 12:30.txt");
      ignore (Mirror.record_folder old "Q1: plans" (id "3f2a9c1b7d4e-2"));
      let t = Mirror.create ~cache_root:at d in
      p "== escaped names at their handles\n  names: %s\n"
        (String.concat ", " (Mirror.names t ""));
      p "  record: %s\n" (record at))

(* An entry drifted from its record after the walk: rewriting it under its
   record gives it the record's spelling, which a rename over it would not. *)
let () =
  mounted Profiles.apfs "rewrite" (fun at ->
      let t = Mirror.create ~cache_root:at d in
      Mirror.write_file t "notes.txt" (link "notes.txt");
      ignore (Mirror.names t "");
      let m = manifests at in
      Fs.rename (Filename.concat m "notes.txt") (Filename.concat m "NOTES.txt");
      Mirror.write_file t "notes.txt" (link "notes.txt");
      p "== a file rewritten under its record\n  spelled: %s\n  names: %s\n"
        (show (spelling at "notes.txt"))
        (String.concat ", " (Mirror.names t "")))

(* A case-only folder move stopped after the rename, its marker not yet
   rewritten: both spellings reach it, as the record check finds. *)
let () =
  mounted Profiles.apfs "crash" (fun at ->
      let old = Mirror.create ~kind:Unknown ~cache_root:at d in
      let a = id "3f2a9c1b7d4e-1" in
      ignore (Mirror.record_folder old "A" a);
      Fs.durable_replace
        (Filename.concat
           (Filename.concat at "docs/folders")
           (Folder_id.to_string a))
        (Yojson.Safe.to_string
           (`Assoc
              [
                ("parent", `String Folder_id.(to_string root));
                ("name", `String "a");
              ]));
      let m = manifests at in
      Fs.rename (Filename.concat m "A") (Filename.concat m "a");
      let t = Mirror.create ~cache_root:at d in
      p "== a case-only folder move cut short\n";
      p "  names: %s\n" (String.concat ", " (Mirror.names t ""));
      p "  A: %s\n" (kind t "A");
      p "  a: %s\n" (kind t "a");
      p "  record: %s\n" (record at))

(* The kind is the mirror tree's, which a filesystem of its own can hold. *)
let () =
  let at = "/spelling-nested" in
  Mock.mount Profiles.ext4 ~at;
  Mock.mount Profiles.apfs ~at:(manifests at);
  Fun.protect
    ~finally:(fun () ->
      Fs.unmount ~at:(manifests at);
      Fs.unmount ~at)
    (fun () ->
      let t = Mirror.create ~cache_root:at d in
      ignore (Mirror.names t "");
      p "== an apfs tree in an ext4 domain\n  record: %s\n" (record at))

(* Lookups on a known kind leave nothing behind; on an unknown one the
   records they read are remembered once older than the clock's grain. *)
let () =
  let grows kind_ name =
    mounted Profiles.ext4 name (fun at ->
        let t = Mirror.create ?kind:kind_ ~cache_root:at d in
        let folders = List.init 50 (Printf.sprintf "f%02d") in
        List.iteri
          (fun i f ->
            ignore
              (Mirror.record_folder t f
                 (id (Printf.sprintf "3f2a9c1b7d%02x-1" i)));
            Mirror.write_file t (f ^ "/x") (link "x"))
          folders;
        Unix.sleepf 2.1;
        let walk () =
          List.iter
            (fun f ->
              ignore (Mirror.names t f);
              ignore (Mirror.kind t (f ^ "/x")))
            folders
        in
        walk ();
        walk ();
        Obj.reachable_words (Obj.repr t))
  in
  let baseline kind_ name =
    mounted Profiles.ext4 name (fun at ->
        let t = Mirror.create ?kind:kind_ ~cache_root:at d in
        ignore (Mirror.kind t "");
        Obj.reachable_words (Obj.repr t))
  in
  let growth kind_ name = grows kind_ name - baseline kind_ (name ^ "-empty") in
  p "== words held after walking 50 folders\n";
  p "  exact, detected: under 100: %b\n" (growth None "exact" < 100);
  p "  unknown: over 1000: %b\n" (growth (Some Unknown) "unknown" > 1000)
