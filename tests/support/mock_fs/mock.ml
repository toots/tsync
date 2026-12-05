(* An in-memory filesystem for tests (spec 09 §5.7): nothing reaches the
   operating system. A profile decides which names share a slot, what is kept,
   listed and refused. *)

open Tsync_core

type profile = {
  name : string;
  slot : dir:string -> string -> string;
      (** names of one folder with one slot are one name there; [dir] is the
          folder's stored path below the mount *)
  store : string -> string;  (** the spelling kept when a name is created *)
  refuse : dir:string -> string -> Unix.error option;
  list : string -> string;  (** the spelling a listing gives for a stored one *)
  rename_excl : bool;  (** whether a rename can refuse to replace *)
  fs_type : string;  (** what {!Fs.fs_type} reports *)
  keeps_spelling : bool;
      (** whether a rename that replaces another entry of its name's class keeps
          that entry's spelling, as APFS does *)
}

type node = { ino : int; mutable content : content; mutable mtime : int }
and content = File of string | Dir of (string * node) list ref

type t = { profile : profile; root : node; dev : int; m : Mutex.t }

let counter = Atomic.make 1
let fresh () = Atomic.fetch_and_add counter 1
let now () = Int.of_float (Unix.gettimeofday () *. 1e9)
let mk content = { ino = fresh (); content; mtime = now () }
let fail e op p = raise (Unix.Unix_error (e, op, p))

let create profile =
  { profile; root = mk (Dir (ref [])); dev = fresh (); m = Mutex.create () }

let components ~at p =
  if p = at then []
  else (
    let n = String.length at + 1 in
    List.filter (( <> ) "")
      (String.split_on_char '/' (String.sub p n (String.length p - n))))

let entries op p n =
  match n.content with Dir e -> e | File _ -> fail Unix.ENOTDIR op p

let find t ~dir entries name =
  let s = t.profile.slot ~dir (t.profile.store name) in
  List.find_opt (fun (stored, _) -> t.profile.slot ~dir stored = s) !entries

let join dir stored = if dir = "" then stored else dir ^ "/" ^ stored

(* The folder holding [p]'s last component: its entries, its stored path and
   the leaf. A change of its entries moves its times, as on a real filesystem. *)
let parent t ~at op p =
  match List.rev (components ~at p) with
    | [] -> fail Unix.EBUSY op p
    | leaf :: rest ->
        let node, dir =
          List.fold_left
            (fun (n, dir) c ->
              match find t ~dir (entries op p n) c with
                | Some (stored, child) -> (child, join dir stored)
                | None -> fail Unix.ENOENT op p)
            (t.root, "") (List.rev rest)
        in
        (entries op p node, dir, leaf, node)

let resolve t ~at op p =
  if components ~at p = [] then t.root
  else (
    let e, dir, leaf, _ = parent t ~at op p in
    match find t ~dir e leaf with
      | Some (_, n) -> n
      | None -> fail Unix.ENOENT op p)

let admit t ~dir op p leaf =
  Option.iter (fun e -> fail e op p) (t.profile.refuse ~dir leaf)

let stats t n : Unix.LargeFile.stats =
  let kind, size, nlink =
    match n.content with
      | File s -> (Unix.S_REG, String.length s, 1)
      | Dir e -> (Unix.S_DIR, List.length !e, 2)
  in
  let time = Float.of_int n.mtime /. 1e9 in
  {
    st_dev = t.dev;
    st_ino = n.ino;
    st_kind = kind;
    st_perm = 0o700;
    st_nlink = nlink;
    st_uid = 0;
    st_gid = 0;
    st_rdev = 0;
    st_size = Int64.of_int size;
    st_atime = time;
    st_mtime = time;
    st_ctime = time;
  }

let changed folder = folder.mtime <- now ()

let insert t ~dir op p (e, folder) leaf node =
  admit t ~dir op p leaf;
  match find t ~dir e leaf with
    | Some _ -> fail Unix.EEXIST op p
    | None ->
        e := (t.profile.store leaf, node) :: !e;
        changed folder

(* By name: a hard link is a second entry of the same node. *)
let without (e, folder) stored =
  e := List.filter (fun (s, _) -> s <> stored) !e;
  changed folder

let is_empty n = match n.content with Dir e -> !e = [] | File _ -> false

(* A case-only rename reaches its own entry: only the spelling changes. *)
let rename t ~at ~noreplace a b =
  let ea, dira, la, fa = parent t ~at "rename" a in
  let eb, dirb, lb, fb = parent t ~at "rename" b in
  let stored, node =
    match find t ~dir:dira ea la with
      | Some x -> x
      | None -> fail Unix.ENOENT "rename" a
  in
  admit t ~dir:dirb "rename" b lb;
  let move ?(spelling = t.profile.store lb) () =
    without (ea, fa) stored;
    eb := (spelling, node) :: !eb;
    changed fb
  in
  let replace held =
    without (eb, fb) held;
    if t.profile.keeps_spelling then move ~spelling:held () else move ()
  in
  match find t ~dir:dirb eb lb with
    | None -> move ()
    | Some _ when noreplace -> fail Unix.EEXIST "rename" b
    | Some (_, target) when target == node -> move ()
    | Some (held, target) -> (
        match (node.content, target.content) with
          | File _, File _ -> replace held
          | Dir _, Dir _ when is_empty target -> replace held
          | Dir _, Dir _ -> fail Unix.ENOTEMPTY "rename" b
          | File _, Dir _ -> fail Unix.EISDIR "rename" b
          | Dir _, File _ -> fail Unix.ENOTDIR "rename" b)

(* Called with a rename's destination before it is done, outside the
   filesystem's lock, so a test can hold the rename there. *)
let before_rename : (string -> unit) ref = ref ignore

let backend t ~at : Fs.backend =
  let locked f = Mutex.protect t.m f in
  {
    stat = (fun p -> locked (fun () -> stats t (resolve t ~at "stat" p)));
    lstat = (fun p -> locked (fun () -> stats t (resolve t ~at "lstat" p)));
    read =
      (fun p ->
        locked (fun () ->
            match (resolve t ~at "open" p).content with
              | File s -> s
              | Dir _ -> fail Unix.EISDIR "read" p));
    create =
      (fun p data ->
        locked (fun () ->
            let e, dir, leaf, folder = parent t ~at "open" p in
            insert t ~dir "open" p (e, folder) leaf (mk (File data))));
    rename =
      (fun a b ->
        !before_rename b;
        locked (fun () -> rename t ~at ~noreplace:false a b));
    rename_noreplace =
      (fun a b ->
        !before_rename b;
        if not t.profile.rename_excl then fail Unix.EINVAL "rename" b;
        locked (fun () -> rename t ~at ~noreplace:true a b));
    link =
      (fun a b ->
        locked (fun () ->
            let node = resolve t ~at "link" a in
            (match node.content with
              | Dir _ -> fail Unix.EPERM "link" a
              | File _ -> ());
            let e, dir, leaf, folder = parent t ~at "link" b in
            insert t ~dir "link" b (e, folder) leaf node));
    unlink =
      (fun p ->
        locked (fun () ->
            let e, dir, leaf, folder = parent t ~at "unlink" p in
            match find t ~dir e leaf with
              | Some (stored, { content = File _; _ }) ->
                  without (e, folder) stored
              | Some _ -> fail Unix.EPERM "unlink" p
              | None -> fail Unix.ENOENT "unlink" p));
    mkdir =
      (fun p _ ->
        locked (fun () ->
            if components ~at p = [] then fail Unix.EEXIST "mkdir" p;
            let e, dir, leaf, folder = parent t ~at "mkdir" p in
            insert t ~dir "mkdir" p (e, folder) leaf (mk (Dir (ref [])))));
    rmdir =
      (fun p ->
        locked (fun () ->
            let e, dir, leaf, folder = parent t ~at "rmdir" p in
            match find t ~dir e leaf with
              | Some (stored, { content = Dir d; _ }) ->
                  if !d <> [] then fail Unix.ENOTEMPTY "rmdir" p;
                  without (e, folder) stored
              | Some _ -> fail Unix.ENOTDIR "rmdir" p
              | None -> fail Unix.ENOENT "rmdir" p));
    readdir =
      (fun p ->
        locked (fun () ->
            List.map
              (fun (stored, _) -> t.profile.list stored)
              !(entries "readdir" p (resolve t ~at "readdir" p))));
    file_times =
      (fun p ->
        locked (fun () ->
            let n = resolve t ~at "times" p in
            (n.mtime, n.mtime)));
    fsync_dir = ignore;
    fs_type = t.profile.fs_type;
    stored_name =
      (fun p ->
        locked (fun () ->
            let e, dir, leaf, _ = parent t ~at "getattrlist" p in
            match find t ~dir e leaf with
              | Some (stored, _) -> stored
              | None -> fail Unix.ENOENT "getattrlist" p));
  }

(* A fresh filesystem of this profile at [at], which must not exist on disk. *)
let mount profile ~at = Fs.mount ~at (backend (create profile) ~at)
