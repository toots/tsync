type bigstring = Bigstring.t

external pread_ : Unix.file_descr -> bigstring -> int -> int -> int64 -> int
  = "tsync_pread"

external pwrite_ : Unix.file_descr -> bigstring -> int -> int -> int64 -> int
  = "tsync_pwrite"

external fsync_ : Unix.file_descr -> unit = "tsync_fsync"
external syncfs_ : Unix.file_descr -> unit = "tsync_syncfs"
external reserve_ : Unix.file_descr -> int64 -> unit = "tsync_reserve"
external statvfs_ : string -> int64 * int64 * int64 = "tsync_statvfs"
external flock_ : Unix.file_descr -> bool -> bool -> bool = "tsync_flock"
external funlock_ : Unix.file_descr -> unit = "tsync_funlock"
external rename_noreplace_ : string -> string -> unit = "tsync_rename_noreplace"
external clone_ : string -> string -> unit = "tsync_clone"
external terminal_columns_ : Unix.file_descr -> int = "tsync_terminal_columns"
external drop_mapped_pages : bigstring -> unit = "tsync_drop_mapped_pages"
external is_network_fs_ : string -> bool = "tsync_is_network_fs"
external fs_type_ : string -> string option = "tsync_fs_type"
external stored_name_ : string -> string option = "tsync_stored_name"
external open_nofollow_ : string -> Unix.file_descr = "tsync_open_nofollow"
external is_macos_ : unit -> bool = "tsync_is_macos"
external peer_same_user : Unix.file_descr -> bool = "tsync_peer_same_user"
external raise_nofile : int -> int = "tsync_raise_nofile"
external unix_rename : string -> string -> unit = "tsync_rename"
external unix_unlink : string -> unit = "tsync_unlink"
external gone_or_going : string -> bool = "tsync_gone_or_going"
external is_private : string -> bool = "tsync_is_private"
external owned_by_this_user : string -> bool = "tsync_owned_by_this_user"
external end_with_this_process : int -> unit = "tsync_end_with_this_process"
external std_handle_missing_ : int -> bool = "tsync_std_handle_missing"
external times_ : string -> int * int = "tsync_times"
external ftimes_ : Unix.file_descr -> int * int = "tsync_ftimes"
external set_times_ : string -> int -> int -> unit = "tsync_set_times"

let std_handle_missing = function
  | `Stdin -> std_handle_missing_ 0
  | `Stdout -> std_handle_missing_ 1
  | `Stderr -> std_handle_missing_ 2

let attach_missing_handles () =
  let attach stream fd flag =
    if std_handle_missing stream then (
      let null = Unix.openfile Filename.null [flag] 0 in
      Unix.dup2 ~cloexec:false null fd;
      Unix.close null)
  in
  attach `Stdin Unix.stdin Unix.O_RDONLY;
  attach `Stdout Unix.stdout O_WRONLY;
  attach `Stderr Unix.stderr O_WRONLY

external make_private : string -> unit = "tsync_make_private"

let is_macos = is_macos_ ()
let rec eintr f = try f () with Unix.Unix_error (Unix.EINTR, _, _) -> eintr f

(* Every call is retried on EINTR and raises a classified failure. *)
let sys ?(op = "") f =
  try eintr f
  with Unix.Unix_error (e, fn, arg) ->
    raise (Fail.E (Fail.of_unix ~op e fn arg))

let absent_errno = function Unix.ENOENT | Unix.ENOTDIR -> true | _ -> false

(* Windows answers access denied for a path whose unlink is in flight, until
   that unlink's handle closes. *)
let opt f =
  match eintr f with
    | v -> Some v
    | exception Unix.Unix_error (e, _, _) when absent_errno e -> None
    | exception Unix.Unix_error (Unix.EACCES, _, arg)
      when Sys.win32 && gone_or_going arg ->
        None
    | exception Unix.Unix_error (e, fn, arg) ->
        raise (Fail.E (Fail.of_unix e fn arg))

(* 09 §5.7: a test mounts a filesystem of its own at a path; every path-based
   operation below goes to it. Each raises [Unix_error] as the system call
   would. *)
type backend = {
  stat : string -> Unix.LargeFile.stats;
  lstat : string -> Unix.LargeFile.stats;
  read : string -> string;
  create : string -> string -> unit;
  rename : string -> string -> unit;
  rename_noreplace : string -> string -> unit;
  link : string -> string -> unit;
  unlink : string -> unit;
  mkdir : string -> int -> unit;
  rmdir : string -> unit;
  readdir : string -> string list;
  file_times : string -> int * int;
  fsync_dir : string -> unit;
  fs_type : string;
  stored_name : string -> string;
}

let mounts : (string * backend) list Atomic.t = Atomic.make []
let mount ~at b = Atomic.set mounts ((at, b) :: Atomic.get mounts)

let unmount ~at =
  Atomic.set mounts (List.filter (fun (a, _) -> a <> at) (Atomic.get mounts))

let mounted p =
  match Atomic.get mounts with
    | [] -> None
    | ms ->
        List.find_map
          (fun (at, b) ->
            if p = at || String.starts_with ~prefix:(at ^ "/") p then Some b
            else None)
          ms

(* A descriptor has no equivalent on a mounted filesystem. *)
let unmounted ~op p =
  if mounted p <> None then
    invalid_arg (op ^ ": " ^ p ^ " is on a test filesystem")

let both ~op a b ~sys ~mock =
  match (mounted a, mounted b) with
    | None, None -> sys a b
    | Some x, Some _ -> mock x a b
    | _ -> raise (Unix.Unix_error (Unix.EXDEV, op, a))

let on p ~sys ~mock = match mounted p with Some b -> mock b p | None -> sys p

let stat_opt p =
  opt (fun () -> on p ~sys:Unix.LargeFile.stat ~mock:(fun b -> b.stat))

let lstat_opt p =
  opt (fun () -> on p ~sys:Unix.LargeFile.lstat ~mock:(fun b -> b.lstat))

let sys_unlink p = on p ~sys:unix_unlink ~mock:(fun b -> b.unlink)
let sys_rmdir p = on p ~sys:Unix.rmdir ~mock:(fun b -> b.rmdir)

let sys_mkdir p perm =
  match mounted p with Some b -> b.mkdir p perm | None -> Unix.mkdir p perm

let sys_rename = both ~op:"rename" ~sys:unix_rename ~mock:(fun b -> b.rename)
let sys_link = both ~op:"link" ~sys:Unix.link ~mock:(fun b -> b.link)

let rename_if_absent a b =
  match lstat_opt b with
    | Some _ -> raise (Unix.Unix_error (Unix.EEXIST, "rename", b))
    | None -> sys_rename a b

(* NFS, CIFS and some FUSE filesystems refuse a no-replace rename as an
   invalid or unsupported call (macOS's ENOTSUP is unknown to Unix): a file is
   linked then, which never replaces. Windows's rename never replaces, so its
   refusals stand.
   ponytail: a directory, or a file on a filesystem without links, is renamed
   after a check that races other writers, which tsync's key locks exclude. *)
let sys_rename_noreplace a b =
  try
    both ~op:"rename" ~sys:rename_noreplace_
      ~mock:(fun b -> b.rename_noreplace)
      a b
  with
  | Unix.Unix_error
      ((Unix.EINVAL | Unix.ENOSYS | Unix.EOPNOTSUPP | Unix.EUNKNOWNERR _), _, _)
  when not Sys.win32
  -> (
    match lstat_opt a with
      | Some { st_kind = S_DIR; _ } -> rename_if_absent a b
      | _ -> (
          match sys_link a b with
            | () -> sys_unlink a
            | exception
                Unix.Unix_error
                  ((Unix.EPERM | Unix.EOPNOTSUPP | Unix.EMLINK), _, _) ->
                rename_if_absent a b))

let exists p = stat_opt p <> None

type times = { mtime : int; created : int }

(* 1980-01-02: a creation time before it is FAT's unset 1980-01-01, read in
   whatever zone the mount gives, or another platform's zero. *)
let created_floor = 315_619_200_000_000_000
let creation ~mtime created = if created < created_floor then mtime else created
let times_of (mtime, created) = { mtime; created = creation ~mtime created }
let sets_created = Sys.win32 || is_macos
let carried_over ~held t = { t with created = min held.created t.created }
let now () = Int.of_float (Unix.gettimeofday () *. 1e9)
let seconds ns = Float.of_int ns /. 1e9

let times p =
  times_of (sys (fun () -> on p ~sys:times_ ~mock:(fun b -> b.file_times)))

let ftimes fd = times_of (sys (fun () -> ftimes_ fd))

let set_times p t =
  unmounted ~op:"set_times" p;
  sys (fun () -> set_times_ p t.mtime t.created)

let kind p =
  match lstat_opt p with
    | None -> `Absent
    | Some st -> (
        match st.st_kind with
          | Unix.S_DIR -> `Dir
          | S_REG -> `File
          | S_LNK -> `Link
          | _ -> `Other)

let is_dir p =
  match stat_opt p with Some { st_kind = S_DIR; _ } -> true | _ -> false

let unix_openfile p flags perm =
  unmounted ~op:"open" p;
  Unix.openfile p (Unix.O_CLOEXEC :: Unix.O_SHARE_DELETE :: flags) perm

let openfile ?(perm = 0o600) p flags =
  sys (fun () -> unix_openfile p flags perm)

let close fd = try Unix.close fd with _ -> ()
let with_fd fd f = Fun.protect ~finally:(fun () -> close fd) (fun () -> f fd)

let or_close fd f =
  match f fd with
    | v -> v
    | exception e ->
        close fd;
        raise e

(* Most reads are records under a kilobyte, and a block above 256 words is a
   malloc of its own until the GC sweeps it.

   A length of 0 may be a pipe or a /proc file. *)
(* Read straight into a string of the file's length; only a file that grew or
   reports no length (a pipe, procfs) reads on into a buffer. *)
let read_fd_all fd =
  let size = Int64.to_int (sys (fun () -> Unix.LargeFile.fstat fd)).st_size in
  let bytes = Bytes.create size in
  let rec fill off =
    if off = size then off
    else (
      let n = sys (fun () -> Unix.read fd bytes off (size - off)) in
      if n = 0 then off else fill (off + n))
  in
  let filled = fill 0 in
  if filled < size then Bytes.sub_string bytes 0 filled
  else (
    let rest = Buffer.create 1024 and chunk = Bytes.create 4096 in
    let rec go () =
      let n = sys (fun () -> Unix.read fd chunk 0 4096) in
      if n > 0 then (
        Buffer.add_subbytes rest chunk 0 n;
        go ())
    in
    go ();
    if Buffer.length rest = 0 then Bytes.unsafe_to_string bytes
    else Bytes.unsafe_to_string bytes ^ Buffer.contents rest)

let read_file_opt p =
  match mounted p with
    | Some b -> opt (fun () -> b.read p)
    | None -> (
        match opt (fun () -> unix_openfile p [O_RDONLY] 0) with
          | None -> None
          | Some fd -> Some (with_fd fd read_fd_all))

(* A line longer than the chunk is assembled in [line]. *)
let fold_fd_lines fd f acc =
  let size = Int64.to_int (sys (fun () -> Unix.LargeFile.fstat fd)).st_size in
  let len = if size = 0 then 1024 else Int.min 65536 (size + 1) in
  let chunk = Bytes.create len and line = Buffer.create 256 in
  let rec cut acc off stop =
    match Bytes.index_from_opt chunk off '\n' with
      | Some i when i < stop ->
          Buffer.add_subbytes line chunk off (i - off);
          let l = Buffer.contents line in
          Buffer.clear line;
          cut (f acc l) (i + 1) stop
      | _ ->
          Buffer.add_subbytes line chunk off (stop - off);
          acc
  in
  let rec go acc =
    match sys (fun () -> Unix.read fd chunk 0 len) with
      | 0 -> f acc (Buffer.contents line)
      | n -> go (cut acc 0 n)
  in
  go acc

let fold_lines_opt p f acc =
  match mounted p with
    | Some b ->
        Option.map
          (fun s -> List.fold_left f acc (String.split_on_char '\n' s))
          (opt (fun () -> b.read p))
    | None -> (
        match opt (fun () -> unix_openfile p [O_RDONLY] 0) with
          | None -> None
          | Some fd -> Some (with_fd fd (fun fd -> fold_fd_lines fd f acc)))

let read_file p =
  match read_file_opt p with
    | Some s -> s
    | None -> Fail.absent "%s: no such file" p

let readdir_opt p =
  match mounted p with
    | Some b -> Option.map (List.sort compare) (opt (fun () -> b.readdir p))
    | None -> (
        match opt (fun () -> Unix.opendir p) with
          | None -> None
          | Some dh ->
              Fun.protect
                ~finally:(fun () -> try Unix.closedir dh with _ -> ())
                (fun () ->
                  let rec go acc =
                    match eintr (fun () -> Unix.readdir dh) with
                      | "." | ".." -> go acc
                      | n -> go (n :: acc)
                      | exception End_of_file -> acc
                      | exception Unix.Unix_error (e, fn, a) ->
                          raise (Fail.E (Fail.of_unix e fn a))
                  in
                  Some (List.sort compare (go []))))

let readdir p = Option.value ~default:[] (readdir_opt p)

let write_all fd s =
  let b = Bytes.unsafe_of_string s in
  let rec go o =
    if o < Bytes.length b then (
      let n = sys (fun () -> Unix.write fd b o (Bytes.length b - o)) in
      if n <= 0 then Fail.raise_ Fail.Local "short write";
      go (o + n))
  in
  go 0

let fsync fd = sys (fun () -> fsync_ fd)

(* Windows cannot open a directory to flush it, and has nothing to flush: NTFS
   journals metadata and renames are written through (cloud-files §5.1). *)
let fsync_dir d =
  match mounted d with
    | Some b -> b.fsync_dir d
    | None when Sys.win32 -> ()
    | None -> (
        match opt (fun () -> Unix.openfile d [O_RDONLY; O_CLOEXEC] 0) with
          | None -> ()
          | Some fd -> with_fd fd fsync)

let mkdir_p ?(perm = 0o700) ?(durable = true) d =
  let rec go d =
    if d = "" || d = "/" || d = "." then ()
    else (
      match stat_opt d with
        | Some _ -> ()
        | None -> (
            go (Filename.dirname d);
            match eintr (fun () -> sys_mkdir d perm) with
              | () ->
                  (* Windows ignores the mode, so a private one is applied. *)
                  if Sys.win32 && perm land 0o077 = 0 then make_private d;
                  if durable then fsync_dir (Filename.dirname d)
              | exception Unix.Unix_error (Unix.EEXIST, _, _) -> ()
              | exception Unix.Unix_error (e, fn, a) ->
                  raise (Fail.E (Fail.of_unix e fn a))))
  in
  go d

let unlink_quiet p = try eintr (fun () -> sys_unlink p) with _ -> ()

(* Answers whether something was removed; any error but absence is raised. *)
let release p =
  match opt (fun () -> sys_unlink p) with Some () -> true | None -> false

let temp_in dir = Filename.concat dir (Names.temp_name ())

let write_temp_with ?(sync = true) ?(perm = 0o600) dir write =
  let tmp = temp_in dir in
  let fd = openfile ~perm tmp [O_WRONLY; O_CREAT; O_EXCL] in
  (try
     (* Windows ignores the mode, so a private one is applied before any byte. *)
     if Sys.win32 && perm land 0o077 = 0 then make_private tmp;
     with_fd fd (fun fd ->
         write fd;
         if sync then fsync fd)
   with e ->
     unlink_quiet tmp;
     raise e);
  tmp

let write_temp ?sync ?perm dir data =
  match mounted dir with
    | Some b ->
        let tmp = temp_in dir in
        sys (fun () -> b.create tmp data);
        tmp
    | None -> write_temp_with ?sync ?perm dir (fun fd -> write_all fd data)

let rename ?(op = "") a b = sys ~op (fun () -> sys_rename a b)

(* Written aside and linked into place, so [p] is whole or absent, and a link
   never replaces a file. *)
let create_new ?perm p data =
  let dir = Filename.dirname p in
  let tmp = write_temp ?perm dir data in
  Fun.protect
    ~finally:(fun () -> unlink_quiet tmp)
    (fun () -> sys ~op:"link" (fun () -> sys_link tmp p));
  fsync_dir dir

let replace_gen ?(sync = true) ~dir_sync ?perm p data =
  let dir = Filename.dirname p in
  mkdir_p dir;
  let tmp = write_temp ~sync ?perm dir data in
  (try rename tmp p
   with e ->
     unlink_quiet tmp;
     raise e);
  if dir_sync then fsync_dir dir

let durable_replace ?perm p data = replace_gen ~dir_sync:true ?perm p data
let replace ?perm p data = replace_gen ~dir_sync:false ?perm p data

let replace_unsynced ?perm p data =
  replace_gen ~sync:false ~dir_sync:false ?perm p data

let link a b = sys (fun () -> sys_link a b)

(* Durable create-if-absent: the winner's body is whole the instant its name
   appears. *)
let create_if_absent_with ?perm ~on_temp p data =
  let dir = Filename.dirname p in
  mkdir_p dir;
  let tmp = write_temp ?perm dir data in
  Fun.protect
    ~finally:(fun () -> unlink_quiet tmp)
    (fun () ->
      on_temp tmp;
      match eintr (fun () -> sys_link tmp p) with
        | () ->
            fsync_dir dir;
            `Created
        | exception Unix.Unix_error (Unix.EEXIST, _, _) -> `Exists
        | exception
            Unix.Unix_error
              ((Unix.EPERM | Unix.EACCES | Unix.EOPNOTSUPP | Unix.EMLINK), _, _)
          -> (
            (* Android's policy denies link(2) in app data with EACCES (pitfall
               B-8.11). *)
              match eintr (fun () -> sys_rename_noreplace tmp p) with
              | () ->
                  fsync_dir dir;
                  `Created
              | exception Unix.Unix_error (Unix.EEXIST, _, _) -> `Exists
              | exception Unix.Unix_error (e, fn, a) ->
                  raise (Fail.E (Fail.of_unix e fn a)))
        | exception Unix.Unix_error (e, fn, a) ->
            raise (Fail.E (Fail.of_unix e fn a)))

let create_if_absent ?perm p data =
  create_if_absent_with ?perm ~on_temp:ignore p data

let append_durable ?(perm = 0o600) p line =
  let existed = exists p in
  if not existed then mkdir_p (Filename.dirname p);
  let fd = openfile ~perm p [O_WRONLY; O_CREAT; O_APPEND] in
  with_fd fd (fun fd ->
      write_all fd line;
      fsync fd);
  if not existed then fsync_dir (Filename.dirname p)

let rmdir p = sys (fun () -> sys_rmdir p)

let rec rm_rf p =
  match lstat_opt p with
    | None -> ()
    | Some { st_kind = S_DIR; _ } ->
        List.iter (fun n -> rm_rf (Filename.concat p n)) (readdir p);
        ignore (opt (fun () -> sys_rmdir p))
    | Some _ -> ignore (release p)

let pread fd buf ~boff ~len ~off =
  sys (fun () -> pread_ fd buf boff len (Int64.of_int off))

(* Short only at end of file. *)
let pread_full fd buf ~boff ~len ~off =
  let rec go got =
    if got >= len then got
    else (
      let n =
        pread fd buf ~boff:(boff + got) ~len:(len - got) ~off:(off + got)
      in
      if n = 0 then got else go (got + n))
  in
  go 0

let pwrite_all fd buf ~boff ~len ~off =
  let rec go done_ =
    if done_ < len then (
      let n =
        sys (fun () ->
            pwrite_ fd buf (boff + done_) (len - done_)
              (Int64.of_int (off + done_)))
      in
      if n <= 0 then Fail.raise_ Fail.Local "short write";
      go (done_ + n))
  in
  go 0

let write_temp_bigstring ?perm dir b =
  write_temp_with ?perm dir (fun fd ->
      pwrite_all fd b ~boff:0 ~len:(Bigstring.length b) ~off:0)

let reserve fd size =
  if size > 0 then (
    match eintr (fun () -> reserve_ fd (Int64.of_int size)) with
      | () -> ()
      | exception
          Unix.Unix_error ((Unix.EOPNOTSUPP | Unix.ENOSYS | Unix.EINVAL), _, _)
        ->
          sys (fun () -> Unix.LargeFile.ftruncate fd (Int64.of_int size))
      | exception Unix.Unix_error (e, fn, a) ->
          raise (Fail.E (Fail.of_unix e fn a)))

type space = { available : int64; free : int64; total : int64 }

let disk_space p =
  match statvfs_ p with
    | available, free, total -> Some { available; free; total }
    | exception _ -> None

let flock ?(exclusive = true) ?(block = false) fd =
  sys (fun () -> flock_ fd exclusive block)

(* The lock is taken on the temporary file, which becomes the name: no reader
   ever sees the file unlocked. *)
let create_if_absent_locked ?perm p data =
  let fd = ref None in
  let lock tmp =
    let f = openfile tmp [O_RDONLY] in
    fd := Some f;
    if not (flock ~block:true f) then
      Fail.raise_ Fail.Local "cannot lock %s" tmp
  in
  match create_if_absent_with ?perm ~on_temp:lock p data with
    | `Created -> `Created (Option.get !fd)
    | `Exists ->
        Option.iter Unix.close !fd;
        `Exists
    | exception e ->
        Option.iter Unix.close !fd;
        raise e

let funlock fd = funlock_ fd

let lifetime_lock path =
  mkdir_p ~perm:0o700 (Filename.dirname path);
  let fd = unix_openfile path [O_RDWR; O_CREAT] 0o600 in
  match flock ~exclusive:true ~block:false fd with
    | true -> Some fd
    | false ->
        Unix.close fd;
        None
    | exception e ->
        Unix.close fd;
        raise e

(* Windows has no SIGPIPE: a write to a closed socket fails with an error. *)
let ignore_sigpipe () =
  if not Sys.win32 then Sys.set_signal Sys.sigpipe Sys.Signal_ignore

let rename_noreplace a b = sys (fun () -> sys_rename_noreplace a b)

let same_entry a b =
  match (lstat_opt a, lstat_opt b) with
    | Some x, Some y -> x.st_dev = y.st_dev && x.st_ino = y.st_ino
    | _ -> false

let clone a b = sys (fun () -> clone_ a b)

(* A missing path will be made on its nearest existing ancestor's filesystem. *)
let rec is_network_fs p =
  if mounted p <> None then false
  else (
    match is_network_fs_ p with
      | n -> n
      | exception Unix.Unix_error (ENOENT, _, _) when Filename.dirname p <> p ->
          is_network_fs (Filename.dirname p)
      | exception _ -> true)

let rec fs_type p =
  match mounted p with
    | Some b -> Some b.fs_type
    | None -> (
        match opt (fun () -> fs_type_ p) with
          | Some t -> t
          | None when Filename.dirname p <> p -> fs_type (Filename.dirname p)
          | None -> None)

let stored_name p =
  match mounted p with
    | Some b -> opt (fun () -> b.stored_name p)
    | None -> Option.join (opt (fun () -> stored_name_ p))

(* ELOOP means the last component is a symbolic link. *)
let open_nofollow p =
  unmounted ~op:"open" p;
  opt (fun () -> open_nofollow_ p)

(* A private read-only mapping: a file shorter than the mapping is an error,
   never extended. *)
let fd_size fd =
  (sys (fun () -> Unix.LargeFile.fstat fd)).st_size |> Int64.to_int

let map_fd fd =
  let size = fd_size fd in
  if size = 0 then Bigstring.empty
  else
    Bigarray.array1_of_genarray
      (sys (fun () ->
           Unix.map_file fd Bigarray.char Bigarray.c_layout false [| size |]))

let map_file p = with_fd (openfile p [O_RDONLY]) map_fd

let map_removable p =
  if Sys.win32 then Bigstring.of_string (read_file p) else map_file p

let map_range fd ~off ~len =
  if len = 0 then Bigstring.empty
  else
    Bigarray.array1_of_genarray
      (sys (fun () ->
           Unix.map_file fd ~pos:(Int64.of_int off) Bigarray.char
             Bigarray.c_layout false [| len |]))

let read_range ~map fd ~off ~len =
  let size = (sys (fun () -> Unix.LargeFile.fstat fd)).st_size in
  let len = max 0 (min len (Int64.to_int size - off)) in
  if map then map_range fd ~off ~len
  else (
    let buf = Bigstring.create len in
    let n = pread_full fd buf ~boff:0 ~len ~off in
    Bigstring.sub buf ~off:0 ~len:n)

let read_fd_bigstring fd =
  let size = fd_size fd in
  let b = Bigstring.create size in
  let n = pread_full fd b ~boff:0 ~len:size ~off:0 in
  if n = size then b else Bigstring.sub b ~off:0 ~len:n

let sweep_temps ?(older_than = 0.) dir =
  List.iter
    (fun n ->
      if Names.is_temp_name n then (
        let p = Filename.concat dir n in
        let dead =
          match Names.temp_owner n with
            | Some pid -> not (Pid.alive pid)
            | None -> (
                match lstat_opt p with
                  | Some st -> Unix.gettimeofday () -. st.st_mtime > older_than
                  | None -> false)
        in
        if dead then rm_rf p))
    (try readdir dir with _ -> [])

let write_file_for_test p data =
  mkdir_p (Filename.dirname p);
  let fd = openfile ~perm:0o644 p [O_WRONLY; O_CREAT; O_TRUNC] in
  with_fd fd (fun fd -> write_all fd data)

let terminal_columns fd =
  match terminal_columns_ fd with 0 -> None | n -> Some n

let resolve_parent p =
  match
    List.rev
      (List.filter (fun s -> s <> "" && s <> ".") (String.split_on_char '/' p))
  with
    | [] -> "/"
    | leaf :: parents ->
        let parent = "/" ^ String.concat "/" (List.rev parents) in
        Filename.concat
          (try Unix.realpath parent with Unix.Unix_error _ -> parent)
          leaf

let syncfs_is_barrier = not Sys.win32

let syncfs dir =
  if (not Sys.win32) && mounted dir = None then
    Option.iter
      (fun fd -> with_fd fd (fun fd -> sys (fun () -> syncfs_ fd)))
      (opt (fun () -> Unix.openfile dir [O_RDONLY; O_CLOEXEC] 0))
