(* Staged.edits_under and edits_in: the edits of a folder's part of the staged
   tree, read without listing the rest of it. *)

open Tsync_core
open Tsync_checkout
open Mock_fs

let cache_root = "/staged-subtree"
let listed = ref []

(* A name storable as itself that this filesystem refuses even to look up, as
   APFS does invalid UTF-8. *)
let unreadable = "bad\xff"

let refuse_lookup lookup p =
  if Filename.basename p = unreadable then
    raise (Unix.Unix_error (Unix.EINVAL, "lstat", p))
  else lookup p

let () =
  let fs = Mock.create Profiles.ext4 in
  let b = Mock.backend fs ~at:cache_root in
  Fs.mount ~at:cache_root
    {
      b with
      readdir =
        (fun p ->
          listed := p :: !listed;
          b.readdir p);
      stat = refuse_lookup b.stat;
      lstat = refuse_lookup b.lstat;
    }

let staged = Staged.create ~cache_root (Domain_name.v "docs")

let stage rel =
  Staged.write staged rel
    {
      Staged.name = Names.leaf_of rel;
      size = 0;
      times = { Fs.mtime = 0; created = 0 };
      chunk_size = 65536;
      content = Slots [||];
      state = Owed;
    }

(* A leaf ext4 refuses, staged under its handle with a name marker. *)
let long = String.make 300 'l'

let shown p =
  String.concat "/"
    (List.map
       (fun c -> if c = long then "<long>" else c)
       (String.split_on_char '/' p))

let folders_listed () =
  let root = Staged.manifest_path staged "" in
  let rel p =
    if p = root then "/"
    else if Local_name.is_handle p then "<handle>"
    else Filename.basename p
  in
  String.concat " " (List.sort_uniq compare (List.map rel !listed))

let show what edits =
  listed := [];
  let paths = List.sort compare (List.map (fun (p, _) -> shown p) (edits ())) in
  Printf.printf "%s: %s (listed %s)\n" what (String.concat " " paths)
    (folders_listed ())

let () =
  List.iter stage
    ["top.txt"; "a/x"; "a/b/y"; "a/b/deep/z"; "other/w"; long ^ "/v"];
  show "under a" (fun () -> Staged.edits_under staged "a");
  show "under a/b" (fun () -> Staged.edits_under staged "a/b");
  show "in a" (fun () -> Staged.edits_in staged "a");
  show "in root" (fun () -> Staged.edits_in staged "");
  show "under a file" (fun () -> Staged.edits_under staged "other/w");
  show "under a missing folder" (fun () -> Staged.edits_under staged "none");
  show "under a refused name" (fun () -> Staged.edits_under staged long);
  show "under a name refused on lookup" (fun () ->
      Staged.edits_under staged unreadable);
  show "in a name refused on lookup" (fun () ->
      Staged.edits_in staged unreadable);
  show "every edit" (fun () -> Staged.edits staged)
