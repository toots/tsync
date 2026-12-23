open Tsync_core

type slot =
  | Inherit
  | Zero
  | Staged of { body : string; off : int }
      (** [h1]: the body's whole-file digest, the key's [content_id] (04 §2.5).
      *)

type content =
  | Slots of slot array
  | Whole of { body : string; h1 : string option }

type state = Owed | Uploaded of Manifest.t

type edit = {
  name : string;
  size : int;
  times : Fs.times;
  chunk_size : int;
  content : content;
  state : state;
}

let encode_slot = function
  | Inherit -> `Assoc []
  | Zero -> `Assoc [("z", `Bool true)]
  | Staged { body; off } ->
      `Assoc (("u", `String body) :: (if off = 0 then [] else [("o", `Int off)]))

let encode e =
  let fields =
    [
      ("v", `Int 3);
      ("name", `String e.name);
      ("size", `Int e.size);
      ("mtimeNs", `Int e.times.mtime);
      ("createdNs", `Int e.times.created);
      ("chunkSize", `Int e.chunk_size);
    ]
    @ (match e.content with
      | Slots s -> [("slots", `List (Array.to_list (Array.map encode_slot s)))]
      | Whole { body; h1 } ->
          ("whole", `String body)
          :: (match h1 with Some h -> [("h1", `String h)] | None -> []))
    @
      match e.state with
      | Owed -> []
      | Uploaded m -> [("uploaded", `String (Base64.encode_string m.body))]
  in
  Yojson.Safe.to_string (`Assoc fields)

let is_hex16 s = String.length s = 16 && String.for_all Names.is_hexlower s

(* 04 §2.5 reader rules: missing slots mean Zero, extra ones are ignored, a
   [uploaded] that does not decode reads as Owed. *)
let decode body =
  match Yojson.Safe.from_string body with
    | exception _ -> None
    | `Assoc f -> (
        let int n =
          match List.assoc_opt n f with Some (`Int i) -> Some i | _ -> None
        in
        let version = Option.value ~default:3 (int "v") in
        match
          (List.assoc_opt "name" f, int "size", int "mtimeNs", int "createdNs")
        with
          | Some (`String name), Some size, Some mtime, Some created
            when version = 3 && size >= 0 -> (
              let chunk_size =
                match int "chunkSize" with
                  | Some cs when cs > 0 -> Some cs
                  | None -> Some Chunking.default_chunk_size
                  | _ -> None
              in
              match chunk_size with
                | None -> None
                | Some chunk_size ->
                    let n = Chunking.count ~size ~cs:chunk_size in
                    let slot = function
                      | `Assoc s -> (
                          match
                            ( List.assoc_opt "u" s,
                              List.assoc_opt "o" s,
                              List.assoc_opt "z" s )
                          with
                            | Some (`String body), o, _
                              when String.length body > 0 ->
                                Some
                                  (Staged
                                     {
                                       body;
                                       off =
                                         (match o with
                                           | Some (`Int o) -> o
                                           | _ -> 0);
                                     })
                            | None, _, Some (`Bool true) -> Some Zero
                            | None, _, _ -> Some Inherit
                            | _ -> None)
                      | _ -> None
                    in
                    let content =
                      match
                        (List.assoc_opt "whole" f, List.assoc_opt "slots" f)
                      with
                        | Some (`String body), _ ->
                            Some
                              (Whole
                                 {
                                   body;
                                   h1 =
                                     (match List.assoc_opt "h1" f with
                                       | Some (`String h) when is_hex16 h ->
                                           Some h
                                       | _ -> None);
                                 })
                        | _, Some (`List l) ->
                            let parsed = List.map slot l in
                            if List.exists Option.is_none parsed then None
                            else (
                              let a =
                                Array.of_list (List.map Option.get parsed)
                              in
                              Some
                                (Slots
                                   (Array.init n (fun i ->
                                        if i < Array.length a then a.(i)
                                        else Zero))))
                        | None, None -> Some (Slots (Array.make n Zero))
                        | _ -> None
                    in
                    let state =
                      match List.assoc_opt "uploaded" f with
                        | Some (`String b64) -> (
                            match
                              Option.bind
                                (Result.to_option (Base64.decode b64))
                                Manifest.decode
                            with
                              | Some m -> Uploaded m
                              | None -> Owed)
                        | _ -> Owed
                    in
                    Option.map
                      (fun content ->
                        {
                          name;
                          size;
                          times = { mtime; created };
                          chunk_size;
                          content;
                          state;
                        })
                      content)
          | _ -> None)
    | _ -> None

type t = {
  manifests : string;
  chunks : string;
  whole : string;
  mirror_manifests : string;
  mirror_folders : string;
}

let create ~cache_root domain =
  let root =
    Filename.concat
      (Filename.concat cache_root (Domain_name.to_string domain))
      "staged"
  in
  {
    manifests = Filename.concat root "manifests";
    chunks = Filename.concat root "chunks";
    whole = Filename.concat root "whole";
    mirror_manifests =
      Filename.concat
        (Filename.concat
           (Filename.concat cache_root (Domain_name.to_string domain))
           "manifests")
        "";
    mirror_folders =
      Filename.concat
        (Filename.concat cache_root (Domain_name.to_string domain))
        "folders";
  }

let manifest_path t rel = Local_name.path t.manifests rel
let body_path t id = Filename.concat t.chunks id
let whole_path t id = Filename.concat t.whole id

(* Staged manifests mirror the tree, so a path with edits beneath it is a
   directory here: that path itself has no edit.

   01 §2.8: an edit another name records, which the filesystem takes this name
   for, is not this name's. *)
let read t rel =
  let p = manifest_path t rel in
  if Fs.is_dir p then `Absent
  else (
    match Fs.read_file_opt p with
      | None -> `Absent
      | Some b -> (
          match decode b with
            | Some e when e.name <> Names.leaf_of rel -> `Absent
            | Some e -> `Edit e
            | None -> `Unparseable))

(* [encode] writes the name first, so a manifest that begins as one of [leaf]
   records [leaf] without a full decode. *)
let encoded_prefix leaf =
  Printf.sprintf {|{"v":3,"name":%s,|} (Yojson.Safe.to_string (`String leaf))

let recorded_name t rel =
  let p = manifest_path t rel in
  if Fs.is_dir p then None
  else (
    let leaf = Names.leaf_of rel in
    match Fs.read_file_opt p with
      | Some b when String.starts_with ~prefix:(encoded_prefix leaf) b ->
          Some leaf
      | b -> Option.map (fun e -> e.name) (Option.bind b decode))

let clash t rel =
  match recorded_name t rel with
    | Some n when n <> Names.leaf_of rel -> Some n
    | _ -> None

let holds t rel = recorded_name t rel = Some (Names.leaf_of rel)
let edit t rel = match read t rel with `Edit e -> Some e | _ -> None

(* A folder whose edits are all gone leaves its directory here, in the way of
   a file taking its name. *)
let write_edit ?(durable = true) ?moving t rel e =
  (match clash t rel with
    | Some held when Some held <> moving -> Names.name_clash rel held
    | _ -> ());
  Local_name.mkdirs t.manifests (Names.parent_of rel);
  let p = manifest_path t rel in
  if Fs.is_dir p then Fs.rmdir p;
  Local_name.create p (Names.leaf_of rel) (fun p ->
      if durable then Fs.durable_replace p (encode e)
      else Fs.replace p (encode e))

let write ?durable t rel e = write_edit ?durable t rel e

let remove t rel =
  let p = manifest_path t rel in
  if clash t rel = None && Fs.release p then Fs.fsync_dir (Filename.dirname p)

(* An internal leaf, which no user name escapes to (04 §2.5). *)
let set_aside_prefix = ".tsync-bad-"
let is_set_aside_name n = String.starts_with ~prefix:set_aside_prefix n

let set_aside_path p =
  let dir = Filename.dirname p and leaf = Filename.basename p in
  let rec pick n =
    let c =
      Filename.concat dir
        (if n = 1 then set_aside_prefix ^ leaf
         else Printf.sprintf "%s%d-%s" set_aside_prefix n leaf)
    in
    if Fs.exists c then pick (n + 1) else c
  in
  pick 1

(* ponytail: the count of a second set-aside of one name stays in the leaf
   shown; parse it out if two ever coexist. *)
let stood_for rel local =
  let skip =
    if is_set_aside_name local then String.length set_aside_prefix else 0
  in
  Names.join rel (String.sub local skip (String.length local - skip))

(* A folder's real name is its name marker's, else the mirror's at the same
   local path. *)
let folder_name t p local =
  match Fs.read_file_opt (Local_name.name_marker p) with
    | Some n -> n
    | None -> (
        let rel_local =
          String.sub p
            (String.length t.manifests + 1)
            (String.length p - String.length t.manifests - 1)
        in
        let mirror_dir = Filename.concat t.mirror_manifests rel_local in
        match Local_name.reverse_leaf ~folders:t.mirror_folders mirror_dir with
          | Some n -> n
          | None ->
              Option.value ~default:local (Local_name.folder_name mirror_dir))

let is_skipped local =
  Names.is_temp_name local
  || (Names.is_internal_local local && not (is_set_aside_name local))

(* Every decodable file below [dir] is an edit, whatever its name; [deep]
   descends into subfolders. *)
let fold_from ~deep t ~dir ~rel f acc =
  let rec walk dir rel acc =
    List.fold_left
      (fun acc local ->
        if is_skipped local then acc
        else (
          let p = Filename.concat dir local in
          match Fs.lstat_opt p with
            | Some { st_kind = S_DIR; _ } when deep ->
                walk p (Names.join rel (folder_name t p local)) acc
            | Some { st_kind = S_REG; _ } -> visit_file p rel acc
            | _ -> acc))
      acc
      (Option.value ~default:[] (Fs.readdir_opt dir))
  and visit_file p rel acc =
    match Option.bind (Fs.read_file_opt p) decode with
      | Some e -> f acc (`Edit (Names.join rel e.name, e))
      | None -> f acc (`Bad (p, stood_for rel (Filename.basename p)))
  in
  walk dir rel acc

let fold t f acc = fold_from ~deep:true t ~dir:t.manifests ~rel:"" f acc

(* A name the filesystem refuses even to look up holds no edit, as the walk of
   the whole tree finds none there. *)
let unless_refused f x = try f x with Fail.E { kind = Bad_name; _ } -> None

(* The staged directory of folder [rel] and the real path its names record,
   [None] when no edit is staged beneath it. *)

let locate_folder t rel =
  let step found c =
    Option.bind found (fun (dir, real) ->
        let p = Local_name.child dir c in
        if Fs.is_dir p then
          Some (p, Names.join real (folder_name t p (Filename.basename p)))
        else None)
  in
  unless_refused
    (List.fold_left step (Some (t.manifests, "")))
    (if rel = "" then [] else String.split_on_char '/' rel)

let collect ~deep t dir keep =
  match locate_folder t dir with
    | None -> []
    | Some (p, real) ->
        List.rev
          (fold_from ~deep t ~dir:p ~rel:real
             (fun acc -> function
               | `Edit ((rel, _) as x) when keep rel -> x :: acc | _ -> acc)
             [])

let edits t = collect ~deep:true t "" (fun _ -> true)

(* A path with an edit is a file here, so an edit at [dir] itself is read in
   place; an edit is named by its record, so the real names filter what the
   local layout found. *)
let edits_under t dir =
  match unless_refused (edit t) dir with
    | Some e -> [(dir, e)]
    | None -> collect ~deep:true t dir (fun rel -> Names.is_under ~dir rel)

let edits_in t dir =
  collect ~deep:false t dir (fun rel -> Names.parent_of rel = dir)

let move t ~src ~dst =
  match edit t src with
    | None -> ()
    | Some e ->
        let s = manifest_path t src and d = manifest_path t dst in
        (* A case-only rename reaches its own manifest: renamed in place. *)
        if Fs.same_entry s d then (
          Fs.rename s d;
          write_edit ~moving:e.name t dst { e with name = Names.leaf_of dst })
        else (
          write t dst { e with name = Names.leaf_of dst };
          remove t src)

let bodies_named e =
  match e.content with
    | Whole { body; _ } -> [body]
    | Slots s ->
        List.sort_uniq compare
          (Array.to_list
             (Array.map
                (function Staged { body; _ } -> Some body | _ -> None)
                s)
          |> List.filter_map Fun.id)

let slots e =
  match e.content with
    | Slots s -> s
    | Whole _ -> invalid_arg "Staged.slots of a whole edit"

let new_body_id () = Ids.short ()

let open_body ?(create = false) t id =
  Fs.mkdir_p t.chunks;
  Fs.openfile (body_path t id)
    (if create then [O_RDWR; O_CREAT; O_EXCL] else [O_RDWR])

let body_size t id =
  match Fs.lstat_opt (body_path t id) with
    | Some st -> Int64.to_int st.st_size
    | None -> -1

let body_links t id =
  match Fs.lstat_opt (body_path t id) with Some st -> st.st_nlink | None -> 0

(* 04 §2.6: a whole body is never modified in place, so an upload's chunk and
   adoption's digest map it (P6); memory M.2 reads it by position per kernel
   request, on a network mount, which could fault a mapped page, and on
   Windows, where a live mapping would keep its release from unlinking it. *)
let whole t id ~mapped ~off ~len =
  let path = whole_path t id in
  Fs.with_fd
    (Fs.openfile path [O_RDONLY])
    (Fs.read_range
       ~map:(mapped && (not Sys.win32) && not (Fs.is_network_fs path))
       ~off ~len)

let read_whole t id ~off ~len = whole t id ~mapped:false ~off ~len
let map_whole t id ~off ~len = whole t id ~mapped:true ~off ~len

(* A staged slot whose body does not exist is CORRUPT; bytes past a body's end
   within the edit's size are zeros (a staged body is sparse). *)
let read_body t id ~off ~len =
  match Fs.opt (fun () -> Fs.unix_openfile (body_path t id) [O_RDONLY] 0) with
    | None -> Fail.corrupt "staged body %s is missing" id
    | Some fd ->
        Fs.with_fd fd (fun fd ->
            let buf = Bigstring.create len in
            let n = Fs.pread_full fd buf ~boff:0 ~len ~off in
            if n < len then
              Bigarray.Array1.fill
                (Bigstring.sub buf ~off:n ~len:(len - n))
                '\000';
            buf)

let write_body_at fd ~off data =
  Fs.pwrite_all fd data ~boff:0 ~len:(Bigstring.length data) ~off
