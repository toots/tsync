open Tsync_core

let rec without_trailing_slashes path =
  let n = String.length path in
  if n > 1 && path.[n - 1] = '/' then
    without_trailing_slashes (String.sub path 0 (n - 1))
  else path

let sync_root (d : Config.domain) =
  let options =
    Option.fold ~none:[]
      ~some:(fun (f : Config.frontend) -> f.options)
      (Config.frontend d "cloud_files")
  in
  match Config.fstr options "syncRoot" with
    | Some p when String.trim p <> "" -> p
    | _ -> Paths.mount_point d.name

let configured (d : Config.domain) =
  match Config.frontend d "fuse" with
    | Some f -> (
        match Config.fstr f.options "mountPoint" with
          | Some m -> Some (without_trailing_slashes m)
          | None -> Some (Paths.mount_point d.name))
    | None ->
        Option.map (fun _ -> sync_root d) (Config.frontend d "cloud_files")

let holding (config : Config.t) path =
  List.filter_map
    (fun (d : Config.domain) ->
      Option.bind (configured d) (fun mount ->
          let n = String.length mount in
          if path = mount then Some (n, (d, ""))
          else if String.starts_with ~prefix:(mount ^ "/") path then
            Some (n, (d, String.sub path (n + 1) (String.length path - n - 1)))
          else None))
    config.domains
  |> List.sort (fun (a, _) (b, _) -> compare b a)
  |> function
  | (_, held) :: _ -> Some held
  | [] -> None

(* macOS generates the folder's name from the app's and the domain's, without
   its spaces: it is matched on what is left of both. *)
let file_provider_folders (d : Config.domain) =
  let bare s =
    String.to_seq (String.lowercase_ascii s)
    |> Seq.filter (fun c ->
        (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || Char.code c > 127)
    |> String.of_seq
  in
  let wanted = bare ("TsyncApp-" ^ Domain_name.to_string d.name) in
  let dir =
    Filename.concat
      (Option.value ~default:"/" (Sys.getenv_opt "HOME"))
      "Library/CloudStorage"
  in
  (try Array.to_list (Sys.readdir dir) with Sys_error _ -> [])
  |> List.filter (fun name -> bare name = wanted)
  |> List.map (Filename.concat dir)

let folder_id stat path =
  match stat path with
    | { Unix.LargeFile.st_kind = S_DIR; st_dev; st_ino; _ } ->
        Some (st_dev, st_ino)
    | _ | (exception Unix.Unix_error _) -> None

let id_followed = folder_id Unix.LargeFile.stat
let id_itself = folder_id Unix.LargeFile.lstat

let rec nearest_folder path =
  let parent = Filename.dirname path in
  if parent = path || id_followed path <> None then path
  else nearest_folder parent

(* The folder and all that hold it, asked of the filesystem so that links and
   second paths to a folder count. [Unix.realpath] would hold the runtime lock
   while this process serves the mount it asks about. *)
let chain folder =
  let rec up ids dir =
    match id_followed dir with
      | Some id when not (List.mem id ids) ->
          up (id :: ids) (Filename.concat dir Filename.parent_dir_name)
      | _ -> ids
  in
  up [] folder

let shows d path =
  let itself = id_itself path in
  let holders =
    chain
      (if itself <> None then path else nearest_folder (Filename.dirname path))
  in
  let among ids = function Some id -> List.mem id ids | None -> false in
  List.exists
    (fun folder ->
      among holders (id_followed folder) || among (chain folder) itself)
    (Option.to_list (configured d) @ file_provider_folders d)

let decode s =
  let n = String.length s in
  let b = Buffer.create n in
  let octal i = i < n && s.[i] >= '0' && s.[i] <= '7' in
  let rec go i =
    if i < n then
      if s.[i] = '\\' && octal (i + 1) && octal (i + 2) && octal (i + 3) then (
        let v = int_of_string ("0o" ^ String.sub s (i + 1) 3) in
        if v <= 255 then (
          Buffer.add_char b (Char.chr v);
          go (i + 4))
        else (
          Buffer.add_char b '\\';
          go (i + 1)))
      else (
        Buffer.add_char b s.[i];
        go (i + 1))
  in
  go 0;
  Buffer.contents b

let mounted table =
  let rec after_separator = function
    | "-" :: fstype :: source :: _ -> Some (fstype, source)
    | _ :: rest -> after_separator rest
    | [] -> None
  in
  List.filter_map
    (fun line ->
      match String.split_on_char ' ' line with
        | _ :: _ :: _ :: _ :: mount_point :: rest -> (
            match after_separator rest with
              | Some (fstype, "tsync")
                when String.starts_with ~prefix:"fuse." fstype ->
                  Some (decode mount_point)
              | _ -> None)
        | _ -> None)
    (String.split_on_char '\n' table)

let components path =
  List.filter (fun c -> c <> "" && c <> ".") (String.split_on_char '/' path)

let max_links = 40

let resolve ~stops parents =
  let rec walk resolved rest links =
    match rest with
      | [] -> Some resolved
      | ".." :: rest -> walk (Filename.dirname resolved) rest links
      | c :: rest ->
          let next = Filename.concat resolved c in
          if List.mem next stops then Some (String.concat "/" (next :: rest))
          else (
            match Unix.lstat next with
              | { st_kind = S_LNK; _ } when links > 0 ->
                  let target = Unix.readlink next in
                  walk
                    (if Filename.is_relative target then resolved else "/")
                    (components target @ rest)
                    (links - 1)
              | { st_kind = S_LNK; _ } -> None
              | _ -> walk next rest links
              | exception Unix.Unix_error _ -> None)
  in
  walk "/" parents max_links

let canonical ~stops path =
  match List.rev (components path) with
    | [] -> path
    | leaf :: parents -> (
        match resolve ~stops (List.rev parents) with
          | Some parent -> Filename.concat parent leaf
          | None -> path)

let mount_points ?(table = "/proc/self/mountinfo") () =
  try
    let mounted = mounted (Option.value ~default:"" (Fs.read_file_opt table)) in
    match Paths.read_config ~interactive:false () with
      | None -> []
      | Some text ->
          List.filter_map
            (fun (d : Config.domain) ->
              Option.bind (configured d) (fun mount_point ->
                  let mount_point = canonical ~stops:mounted mount_point in
                  if List.mem mount_point mounted then
                    Some (mount_point, Paths.owner_socket d.name)
                  else None))
            (Config.of_user_string text).domains
  with _ -> []
