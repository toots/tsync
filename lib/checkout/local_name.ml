(* 01 §2.8: the local name of a real leaf in the mirror and staged trees. A
   leaf the filesystem refused as itself is filed under its handle, so a lookup
   that misses it as itself tries the handle.
   ponytail: an lstat per component per path; cache per folder if it shows in
   profiles. *)

open Tsync_core

let present p =
  match Fs.lstat_opt p with
    | Some _ -> true
    | None -> false
    | exception Fail.E { kind = Bad_name; _ } -> false

(* The place of [c] in [dir] with its lstat, [None] when nothing is there. A
   refused plain name with no handle in its place raises, as its lstat does. *)
let entry dir c =
  let plain = Names.escape c in
  let p = Filename.concat dir plain in
  let handle () =
    let h = Filename.concat dir (Names.handle c) in
    match Fs.lstat_opt h with
      | Some _ as st -> Some (h, st)
      | None | (exception Fail.E { kind = Bad_name; _ }) -> None
  in
  if plain <> c then (p, Fs.lstat_opt p)
  else (
    match Fs.lstat_opt p with
      | Some _ as st -> (p, st)
      | None -> Option.value (handle ()) ~default:(p, None)
      | exception (Fail.E { kind = Bad_name; _ } as e) -> (
          match handle () with Some found -> found | None -> raise e))

let leaf dir c =
  let plain = Names.escape c in
  if plain <> c || present (Filename.concat dir plain) then plain
  else (
    let h = Names.handle c in
    if present (Filename.concat dir h) then h else plain)

let path root rel =
  if rel = "" then root
  else
    List.fold_left
      (fun dir c -> Filename.concat dir (leaf dir c))
      root
      (String.split_on_char '/' rel)

let is_handle p =
  String.starts_with ~prefix:Names.escape_prefix (Filename.basename p)

(* [f] at [p], the place of a new entry for [c]: as itself, or under its handle
   when the filesystem refuses the name. *)
let create p c f =
  try f p
  with Fail.E { kind = Bad_name; _ } when Filename.basename p = c ->
    f (Filename.concat (Filename.dirname p) (Names.handle c))

let name_marker dir = Filename.concat dir ".tsync-name"
let dir_marker dir = Filename.concat dir ".tsync-dir"

let marker p =
  Option.bind
    (Fs.read_file_opt (dir_marker p))
    (fun b ->
      match Folder.classify_marker b with `Marker m -> Some m | _ -> None)

(* The leaf the mirror's reverse entry under [folders] gives the folder at
   [p], which a move writes before it renames the directory. *)
let reverse_leaf ~folders p =
  Option.bind (marker p) (fun (m : Folder.marker) ->
      Option.bind
        (Fs.read_file_opt (Filename.concat folders (Folder_id.to_string m.id)))
        (fun b ->
          match Yojson.Safe.from_string b with
            | `Assoc f -> (
                match List.assoc_opt "name" f with
                  | Some (`String n) -> Some n
                  | _ -> None)
            | _ | (exception _) -> None))

(* The real leaf a folder at [p] records: its marker's name, else its name
   marker. *)
let folder_name p =
  match marker p with
    | Some m -> Some m.name
    | None -> Fs.read_file_opt (name_marker p)

(* Each missing directory of [rel] below [root], a handle one with its name
   marker. *)
let mkdirs ?durable root rel =
  ignore
    (List.fold_left
       (fun dir c ->
         let p = Filename.concat dir (leaf dir c) in
         if present p then p
         else
           create p c (fun p ->
               Fs.mkdir_p ?durable p;
               if is_handle p then Fs.durable_replace (name_marker p) c;
               p))
       root
       (if rel = "" then [] else String.split_on_char '/' rel))
