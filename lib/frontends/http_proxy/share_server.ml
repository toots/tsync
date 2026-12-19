open Tsync_core
open Tsync_store
open Tsync_remote
open Tsync_http
module W = Tsync_http_proxy_client.Proxy_wire

type t = {
  domain : Domain_name.t;
  store : Store.t;
  logo : string option;
  find :
    Folder_id.t ->
    string list ->
    [ `File of Manifest.t | `Folder of Folder_id.t | `Missing ];
  children : Folder_id.t -> Tree.entry list;
  anchor : Folder_id.t -> Folder.anchor option;
}

let entry_name (e : Tree.entry) =
  match e.body with Dir m -> m.name | File m -> m.name

(* security-model §6.3: a root share omits the reserved folder, and a path
   through it is absent. *)
let of_context ?logo (module C : Context.S) =
  let module T = Tree.Make (C) in
  let reserved id name = Folder_id.is_root id && Names.is_reserved name in
  {
    domain = C.domain;
    store = C.store;
    logo;
    find =
      (fun id parts ->
        match parts with
          | first :: _ when reserved id first -> `Missing
          | _ -> T.find id parts);
    children =
      (fun id ->
        List.filter
          (fun e -> not (reserved id (entry_name e)))
          (T.children ~on_unusable:(Skip ignore) id));
    anchor = T.anchor;
  }

exception Refused of Server.response

let refuse status msg = raise (Refused (Server.text status msg))

let manifest_domain body =
  Option.bind (Share_manifest.fields body) Share_manifest.domain

(* 02 §2.14, security §6.3: an invalid manifest is 502, another domain's is
   absent. *)
let load t token =
  let key =
    match Key.share token with Some k -> k | None -> refuse 400 "bad token"
  in
  let body =
    match t.store.get_opt key with
      | Some b -> Bigstring.to_string b
      | None -> refuse 404 "not found"
  in
  let or_corrupt = function
    | Some v -> v
    | None -> refuse 502 "corrupt share manifest"
  and or_refuse = function Ok v -> v | Error why -> refuse 502 why in
  let f = or_corrupt (Share_manifest.fields body) in
  if List.assoc_opt "v" f <> Some (`Int 1) then
    refuse 502 "corrupt share manifest";
  let domain = or_corrupt (Share_manifest.domain f) in
  if not (Domain_name.equal domain t.domain) then refuse 404 "not found";
  if Result.is_ok (Tsync_setup_link.Setup_link.stored_of_string body) then
    refuse 404 "not found";
  (match Share_manifest.expires f with
    | Some expires when expires >= Unix.gettimeofday () -> ()
    | _ -> refuse 410 "link expired");
  let target = or_refuse (Share_manifest.target domain f) in
  {
    Share_manifest.domain;
    target;
    site = or_refuse (Share_manifest.site target f);
    filename = Share_manifest.filename f;
    pending = Share_manifest.pending f;
  }

let claims t token =
  match load t token with _ -> true | exception Refused _ -> false

(* §A9.9: only an answer that the share is absent or expired says it is gone. *)
let share_state t token =
  match load t token with
    | _ -> `Live
    | exception Refused { status = 404 | 410; _ } -> `Gone
    | exception (Refused _ | Fail.E _ | Unix.Unix_error _) -> `Unknown

let mime = Mime.of_name

(* Shortcut files naming a web address: .url, .webloc, .desktop. *)
let link_mimes =
  ["application/x-mswinurl"; "application/x-webloc"; "application/x-desktop"]

let preview_kind m =
  if String.starts_with ~prefix:"image/" m then Some "image"
  else if String.starts_with ~prefix:"audio/" m then Some "audio"
  else if String.starts_with ~prefix:"video/" m then Some "video"
  else if m = "application/vnd.apple.mpegurl" then Some "hls"
  else if m = "application/pdf" then Some "pdf"
  else if String.starts_with ~prefix:"text/html" m then Some "html"
  else if List.mem m link_mimes then Some "link"
  else if String.starts_with ~prefix:"text/" m || m = "application/json" then
    Some "text"
  else None

(* §A9.3: what a browser plays or displays by itself, or a link file the page
   follows. *)
let media name =
  match Option.bind (mime name) preview_kind with
    | Some ("image" | "audio" | "video" | "pdf" | "link") -> true
    | _ -> false

let html_escape s =
  let b = Buffer.create (String.length s) in
  String.iter
    (function
      | '&' -> Buffer.add_string b "&amp;"
      | '<' -> Buffer.add_string b "&lt;"
      | '>' -> Buffer.add_string b "&gt;"
      | '"' -> Buffer.add_string b "&quot;"
      | '\'' -> Buffer.add_string b "&#39;"
      | c -> Buffer.add_char b c)
    s;
  Buffer.contents b

(* security §13: JSON inside a script element cannot close it. *)
let script_json j =
  List.fold_left
    (fun s (sub, by) -> Text.replace_all ~sub ~by s)
    (Yojson.Safe.to_string j)
    [
      ("<", "\\u003c");
      (">", "\\u003e");
      ("&", "\\u0026");
      ("\xe2\x80\xa8", "\\u2028");
      ("\xe2\x80\xa9", "\\u2029");
    ]

(* Single pass: a substituted value is never scanned again. *)
let fill template values =
  let b = Buffer.create (String.length template) in
  let n = String.length template in
  let rec go i =
    if i < n then (
      match
        List.find_opt
          (fun (k, _) ->
            i + String.length k <= n
            && String.sub template i (String.length k) = k)
          values
      with
        | Some (k, v) ->
            Buffer.add_string b v;
            go (i + String.length k)
        | None ->
            Buffer.add_char b template.[i];
            go (i + 1))
  in
  go 0;
  Buffer.contents b

let stem name =
  match String.rindex_opt name '.' with
    | Some i when i > 0 -> String.sub name 0 i
    | _ -> name

let html_headers =
  [
    ("content-type", "text/html; charset=utf-8");
    ("x-content-type-options", "nosniff");
    ("referrer-policy", "no-referrer");
  ]

(* §A9.6: the requester's own claims, which shape only its own answer. *)
let origin ~tls (r : Server.request) =
  let first h =
    Option.map
      (fun v -> String.trim (List.hd (String.split_on_char ',' v)))
      (Codec.header r.headers h)
  in
  let scheme =
    match first "x-forwarded-proto" with
      | Some (("http" | "https") as s) -> s
      | _ -> if tls then "https" else "http"
  in
  let host =
    match first "x-forwarded-host" with
      | Some h -> h
      | None ->
          Option.value ~default:"localhost" (Codec.header r.headers "host")
  in
  scheme ^ "://" ^ host

let share_page ?(waiting = false) ~origin ~token (share : Share_manifest.t) =
  let file = match share.target with `File _ -> true | `Dir _ -> false in
  let title = if file then share.filename else stem share.filename in
  let kinds =
    List.sort_uniq compare
      (List.filter_map
         (fun (ext, m) ->
           Option.map (fun k -> (ext, `String k)) (preview_kind m))
         Mime.table)
  in
  let page =
    fill Share_assets.browse
      [
        ("__PREVIEW_KINDS__", script_json (`Assoc kinds));
        ("__PLAYER_JS__", Share_assets.player);
        ("__OG_IMAGE__", html_escape (origin ^ "/s/" ^ token ^ "/preview"));
        ("__OG_TITLE__", html_escape title);
        ( "__OG_DESC__",
          html_escape
            (if file then "Shared file · tsync" else "Shared folder · tsync") );
        ( "__SHARE_DATA__",
          script_json
            (`Assoc
               ([("base", `String ("/s/" ^ token)); ("title", `String title)]
               @ (if file then [("file", `Bool true)] else [])
               @ (if share.pending then [("pending", `Bool true)] else [])
               @ if waiting then [("waiting", `Bool true)] else [])) );
      ]
  in
  {
    Server.status = 200;
    headers =
      ("cache-control", if share.pending then "no-store" else "private")
      :: html_headers;
    body = String page;
  }

(* security §13: an ASCII fallback plus the RFC 5987 form. *)
let disposition kind name =
  let ascii =
    String.map
      (fun c ->
        if Char.code c < 32 || Char.code c > 126 || c = '"' || c = '\\' then '_'
        else c)
      name
  in
  let pct =
    String.concat ""
      (List.map
         (fun c ->
           match c with
             | 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '-' | '.' | '_' | '~' ->
                 String.make 1 c
             | c -> Printf.sprintf "%%%02X" (Char.code c))
         (List.of_seq (String.to_seq name)))
  in
  Printf.sprintf "%s; filename=\"%s\"; filename*=UTF-8''%s" kind ascii pct

(* §A9.5: one range, [bytes=a-b], [a-] or [-n]. *)
let parse_range size header =
  let digits s = s <> "" && String.for_all (fun c -> c >= '0' && c <= '9') s in
  match header with
    | Some h when String.starts_with ~prefix:"bytes=" h -> (
        match
          String.split_on_char '-' (String.sub h 6 (String.length h - 6))
        with
          | [a; b] when digits a && digits b ->
              let a = int_of_string a and b = int_of_string b in
              if a > b then `Whole
              else if a >= size then `Unsatisfiable
              else `Range (a, min b (size - 1))
          | [a; ""] when digits a ->
              let a = int_of_string a in
              if a >= size then `Unsatisfiable else `Range (a, size - 1)
          | [""; n] when digits n ->
              let n = int_of_string n in
              if n = 0 then `Whole
              else if size = 0 then `Unsatisfiable
              else `Range (max 0 (size - n), size - 1)
          | _ -> `Whole)
    | _ -> `Whole

(* §A9.4: only the chunks the range covers, each checked against its key; a
   chunk missing or failing it aborts the response, which the client then
   sees incomplete. *)
let stream t (m : Manifest.t) ~off ~len feed =
  let stop = off + len in
  let rec go i =
    if i < m.count then (
      let start = i * m.chunk_size in
      let clen = Chunking.length ~size:m.size ~cs:m.chunk_size i in
      if start < stop && start + clen > off then (
        let ck = Manifest.key m i in
        match t.store.get_opt (Key.chunk t.domain ck) with
          | Some b when Bigstring.length b = clen && Chunk_key.names ck b ->
              let lo = max off start - start
              and hi = min stop (start + clen) - start in
              feed (Bigstring.sub b ~off:lo ~len:(hi - lo));
              go (i + 1)
          | _ ->
              Fail.corrupt
                "share: chunk %s is missing or does not match its key"
                (Chunk_key.to_string ck))
      else if start < stop then go (i + 1))
  in
  go 0

(* §A9.5: the served type, reading the first bytes only for an extension the
   table's signatures name. *)
let content_type t (m : Manifest.t) name =
  let head n =
    let b = Buffer.create n in
    stream t m ~off:0 ~len:(min n m.size) (fun c ->
        Buffer.add_string b (Bigstring.to_string c));
    Buffer.contents b
  in
  Mime.served ~size:m.size ~head name

let servable (m : Manifest.t) =
  if m.link <> None then refuse 400 "cannot serve a symlink directly";
  m

let file_response t (r : Server.request) ~name ~inline (m : Manifest.t) =
  let m = servable m in
  let size = m.size in
  let base =
    [
      ( "content-type",
        Option.value ~default:"application/octet-stream" (content_type t m name)
      );
      ( "content-disposition",
        disposition (if inline then "inline" else "attachment") name );
      ("accept-ranges", "bytes");
      ("content-security-policy", "sandbox");
      ("x-content-type-options", "nosniff");
      ("referrer-policy", "no-referrer");
    ]
  in
  let body off len =
    if len = 0 then Server.Empty
    else Server.stream ~length:len (stream t m ~off ~len)
  in
  match parse_range size (Codec.header r.headers "range") with
    | `Unsatisfiable ->
        {
          Server.status = 416;
          headers = [("content-range", Printf.sprintf "bytes */%d" size)];
          body = Empty;
        }
    | `Range (a, b) ->
        {
          Server.status = 206;
          headers =
            base @ [("content-range", Printf.sprintf "bytes %d-%d/%d" a b size)];
          body = body a (b - a + 1);
        }
    | `Whole -> { Server.status = 200; headers = base; body = body 0 size }

let preview_fetchers =
  [
    "facebookexternalhit";
    "facebot";
    "twitterbot";
    "whatsapp";
    "slackbot";
    "telegrambot";
    "discordbot";
    "linkedinbot";
    "skypeuripreview";
  ]

(* §A9.3: a navigation lists [text/html], [*/*] and no header do not; a
   link-preview fetcher gets the page whatever it accepts. *)
let preview_fetcher (r : Server.request) =
  match Codec.header r.headers "user-agent" with
    | None -> false
    | Some agent ->
        let agent = String.lowercase_ascii agent in
        List.exists (Text.contains agent) preview_fetchers

let wants_html (r : Server.request) =
  let navigation =
    match Codec.header r.headers "accept" with
      | None -> false
      | Some accept ->
          List.exists
            (fun range ->
              String.lowercase_ascii
                (String.trim (List.hd (String.split_on_char ';' range)))
              = "text/html")
            (String.split_on_char ',' accept)
  in
  navigation || preview_fetcher r

let manifest_at t key =
  match t.store.get_opt key with
    | Some b -> (
        match Manifest.of_body b with
          | Some m -> m
          | None -> refuse 404 "not found")
    | None -> refuse 404 "not found"

(* security §6.3: a shared folder that was removed is not served. *)
let live_folder t id =
  if (not (Folder_id.is_root id)) && t.anchor id = None then
    refuse 404 "not found"

let checked_parts parts =
  if List.exists (fun p -> p = "." || p = "..") parts then refuse 400 "bad path";
  parts

let path_parts path =
  checked_parts (List.filter (( <> ) "") (String.split_on_char '/' path))

(* §A9.3 [p/]: decoded after the split, so an escaped [/] stays in its name. *)
let url_path_parts path =
  checked_parts
    (List.filter_map
       (function
         | "" -> None
         | p -> (
             match W.unescape p with
               | Some p when String.is_valid_utf_8 p -> Some p
               | _ -> refuse 400 "bad path"))
       (String.split_on_char '/' path))

let listing t id =
  let dirs, files =
    List.partition_map
      (fun (e : Tree.entry) ->
        match e.body with
          | Dir m -> Left m.name
          | File m -> Right (m.name, m.size))
      (t.children id)
  in
  let by_lower a b =
    compare (String.lowercase_ascii a) (String.lowercase_ascii b)
  in
  `Assoc
    [
      ("dirs", `List (List.map (fun d -> `String d) (List.sort by_lower dirs)));
      ( "files",
        `List
          (List.map
             (fun (n, s) -> `Assoc [("name", `String n); ("size", `Int s)])
             (List.sort (fun (a, _) (b, _) -> by_lower a b) files)) );
    ]

let json j =
  {
    Server.status = 200;
    headers =
      [
        ("content-type", "application/json");
        ("x-content-type-options", "nosniff");
      ];
    body = String (Yojson.Safe.to_string j);
  }

let pct_path path =
  String.concat ""
    (List.map
       (fun c ->
         match c with
           | 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '-' | '.' | '_' | '~' | '/'
             ->
               String.make 1 c
           | c -> Printf.sprintf "%%%02X" (Char.code c))
       (List.of_seq (String.to_seq path)))

let file_json t ~url ~name (m : Manifest.t) =
  json
    (`Assoc
       [
         ("url", `String url);
         ("name", `String name);
         ( "contentType",
           match content_type t m name with
             | Some m -> `String m
             | None -> `Null );
         ("size", `Int m.size);
       ])

let entry_name (e : Tree.entry) =
  match e.body with Dir m -> m.Folder.name | File m -> m.Manifest.name

(* §A9.7: members are computed before the response starts, depth first,
   children bytewise by name. *)
let zip_response t ~max_members id filename =
  let root = stem filename in
  let rec walk prefix id acc =
    List.fold_left
      (fun acc (e : Tree.entry) ->
        if List.length acc > max_members then refuse 413 "too many members";
        match e.body with
          | Dir m ->
              let p = prefix ^ "/" ^ m.name in
              walk p m.id (`Dir p :: acc)
          | File m -> `File (prefix ^ "/" ^ m.name, e.key) :: acc)
      acc
      (List.sort
         (fun a b -> compare (entry_name a) (entry_name b))
         (t.children id))
  in
  let members = List.rev (walk root id [`Dir root]) in
  {
    Server.status = 200;
    headers =
      [
        ("content-type", "application/zip");
        ("content-disposition", disposition "attachment" filename);
        ("x-content-type-options", "nosniff");
        ("referrer-policy", "no-referrer");
      ];
    body =
      Server.stream (fun write ->
          let z = Zip.create write in
          List.iter
            (function
              | `Dir name -> Zip.add_dir z ~name ~mtime:0.
              | `File (name, key) -> (
                  match Option.bind (t.store.get_opt key) Manifest.of_body with
                    | Some m when m.link = None ->
                        Zip.add_file z ~name ~mtime:(Fs.seconds m.mtime)
                          (fun feed -> stream t m ~off:0 ~len:m.size feed)
                    | _ -> Log.info "share: %s vanished since the walk" name))
            members;
          Zip.finish z);
  }

let site_dir (sites : Proxy_options.sites) token =
  Filename.concat sites.root token

let site_record t token = Option.get (Key.share_site t.domain token)

(* §A9.9: the record says some server published the share whole, the copy that
   this one did. *)
let published t sites token =
  Fs.is_dir (site_dir sites token)
  && t.store.get_opt (site_record t token) <> None

let remove_site sites token =
  if Key.share token <> None then Fs.rm_rf (site_dir sites token)

(* §A9.9: written aside and renamed, so the static server never serves a file
   half written; a file of the same size and time is kept, which resumes a
   publication without keeping another share's stale file. *)
let publish_file t path (m : Manifest.t) =
  let mtime = Fs.seconds m.mtime in
  match Fs.stat_opt path with
    | Some st
      when st.st_kind = S_REG
           && st.st_size = Int64.of_int m.size
           && Float.abs (st.st_mtime -. mtime) < 1. ->
        ()
    | st ->
        (* A folder of the same name, from an earlier share of this token. *)
        if
          Option.map (fun (s : Unix.LargeFile.stats) -> s.st_kind) st
          = Some S_DIR
        then Fs.rm_rf path;
        let tmp =
          Fs.write_temp_with ~perm:0o644 (Filename.dirname path) (fun fd ->
              (* Windows has no modes to give, and no fchmod. *)
              if not Sys.win32 then Unix.fchmod fd 0o644;
              let off = ref 0 in
              stream t m ~off:0 ~len:m.size (fun b ->
                  let len = Bigstring.length b in
                  Fs.pwrite_all fd b ~boff:0 ~len ~off:!off;
                  off := !off + len))
        in
        Fun.protect ~finally:(fun () -> Fs.unlink_quiet tmp) @@ fun () ->
        Unix.utimes tmp mtime mtime;
        Fs.unix_rename tmp path

(* Anything in a published folder that the shared folder no longer has is
   removed, so the copy is the folder and nothing else. *)
let publish t sites token id =
  let rec walk dir id =
    if Fs.exists dir && not (Fs.is_dir dir) then Fs.unlink_quiet dir;
    Fs.mkdir_p ~durable:false dir;
    Unix.chmod dir 0o755;
    let kept =
      List.filter_map
        (fun (e : Tree.entry) ->
          match e.body with
            | Dir m ->
                walk (Filename.concat dir m.name) m.id;
                Some m.name
            | File m when m.link = None ->
                publish_file t (Filename.concat dir m.name) m;
                Some m.name
            | File _ -> None)
        (List.sort
           (fun a b -> compare (entry_name a) (entry_name b))
           (t.children id))
    in
    List.iter
      (fun name ->
        if not (List.mem name kept) then Fs.rm_rf (Filename.concat dir name))
      (Fs.readdir dir)
  in
  match walk (site_dir sites token) id with
    | () -> (
        match share_state t token with
          | `Live -> t.store.put (site_record t token) Bigstring.empty
          | `Gone ->
              (* A revocation removed the copy while this one was written. *)
              remove_site sites token;
              refuse 404 "not found"
          | `Unknown -> refuse 502 "site not published")
    | exception ((Fail.E _ | Unix.Unix_error _) as e) ->
        Log.err "share: site not published: %s" (Printexc.to_string e);
        refuse 502 "site not published"

(* One publication per token at a time; the locks of tokens published
   accumulate until the server restarts, a few words each. *)
let publishing = Hashtbl.create 16
let publishing_lock = Mutex.create ()

let token_lock token =
  Mutex.protect publishing_lock (fun () ->
      match Hashtbl.find_opt publishing token with
        | Some l -> l
        | None ->
            let l = Rt.Fmutex.create () in
            Hashtbl.replace publishing token l;
            l)

let site_response t (sites : Proxy_options.sites) ~token id =
  if not (published t sites token) then
    Rt.Fmutex.with_lock (token_lock token) (fun () ->
        if not (published t sites token) then publish t sites token id);
  {
    Server.status = 302;
    headers =
      [
        ("location", sites.url ^ "/" ^ token ^ "/");
        ("cache-control", "no-store");
        ("referrer-policy", "no-referrer");
      ];
    body = Empty;
  }

let image_response ~content_type body =
  {
    Server.status = 200;
    headers =
      [("content-type", content_type); ("x-content-type-options", "nosniff")];
    body;
  }

let card = lazy (Base64.decode_exn Share_assets.card_base64)
let making = Rt.Fmutex.create ()

(* Tokens no image could be made for, kept until the process ends. *)
let failed = Hashtbl.create 16
let failed_lock = Mutex.create ()

let has_failed token =
  Mutex.protect failed_lock (fun () -> Hashtbl.mem failed token)

let stored t key =
  match t.store.get_opt key with
    | Some b when Share_preview.valid b -> Some b
    | _ -> None

(* §A9.8: one image made at a time; a request waiting for it reads the store
   again, which the image made before it may have filled. *)
let make_preview ~self ~token ~key ~kind t manifest =
  Rt.Fmutex.with_lock making @@ fun () ->
  match stored t key with
    | Some b -> Some b
    | None when has_failed token -> None
    | None -> (
        ignore (servable (manifest_at t manifest));
        match Share_preview.make ~kind (self ^ "/s/" ^ token ^ "/f") with
          | Some b ->
              (try
                 t.store.put key b;
                 (* A revoke during the decode deleted the image before it
                    was written. *)
                 if t.store.get_opt (Option.get (Key.share token)) = None then
                   ignore (t.store.delete key)
               with Fail.E f ->
                 Log.info "share: preview not stored: %s" f.reason);
              Some b
          | None ->
              Mutex.protect failed_lock (fun () ->
                  Hashtbl.replace failed token ());
              None)

let preview ~self ~token t (share : Share_manifest.t) =
  let key = Option.get (Key.share_preview t.domain token) in
  let image =
    match (share.target, Share_preview.kind_of_name share.filename) with
      | `File manifest, Some kind -> (
          match (stored t key, self) with
            | Some b, _ -> Some b
            | None, Some self
              when (not share.pending) && Share_preview.available ()
                   && not (has_failed token) -> (
                try make_preview ~self ~token ~key ~kind t manifest
                with Refused _ | Fail.E _ -> None)
            | None, _ -> None)
      | _ -> None
  in
  match image with
    | Some b -> image_response ~content_type:"image/jpeg" (Bigstring b)
    | None ->
        image_response ~content_type:"image/png"
          (String (match t.logo with Some b -> b | None -> Lazy.force card))

(* §A9.10 *)
let still_uploading () =
  let r = Server.text 503 "still being uploaded" in
  {
    r with
    headers =
      ("retry-after", "30") :: ("cache-control", "no-store") :: r.headers;
  }

let state_response (share : Share_manifest.t) =
  let r = json (`Assoc [("pending", `Bool share.pending)]) in
  { r with headers = ("cache-control", "no-store") :: r.headers }

(* §A9.10: the page of a pending folder is shown before any of it is there. *)
let page_folder t (share : Share_manifest.t) id =
  if not share.pending then live_folder t id

(* §A9.10: the answer to a request a pending share holds back; [None] when the
   ordinary one stands, what is there of a folder. *)
let held_back ~sites ~page (share : Share_manifest.t) sub r =
  let whole =
    match share.target with
      | `File _ -> true
      | `Dir _ -> share.site && sites <> None && not (preview_fetcher r)
  in
  match sub with
    | _ when not share.pending -> None
    | "preview" | "state" -> None
    | "" when whole && wants_html r -> Some (page ())
    | _ when whole -> Some (still_uploading ())
    | "download" | "prepare" | "progress" -> Some (still_uploading ())
    | _ -> None

let handle ?self ?sites ~tls ~max_zip_members ~token ~sub t (r : Server.request)
    params =
  try
    let share = load t token in
    let param k = List.assoc_opt k params in
    let share_page = share_page ~origin:(origin ~tls r) ~token in
    let page () = share_page ~waiting:true share in
    match held_back ~sites ~page share sub r with
      | Some response -> response
      | None -> (
          try
            match (share.target, sub) with
              | _, "preview" -> preview ~self ~token t share
              | _, "state" -> state_response share
              | `File key, "" when media share.filename ->
                  let m = servable (manifest_at t key) in
                  let response =
                    if wants_html r then share_page share
                    else file_response t r ~name:share.filename ~inline:false m
                  in
                  {
                    response with
                    headers = ("vary", "accept, user-agent") :: response.headers;
                  }
              | `File key, ("" | "download") ->
                  file_response t r ~name:share.filename ~inline:false
                    (manifest_at t key)
              | `File key, "f" ->
                  let m = servable (manifest_at t key) in
                  if param "json" = Some "1" then
                    file_json t
                      ~url:("/s/" ^ token ^ "/f")
                      ~name:share.filename m
                  else file_response t r ~name:share.filename ~inline:true m
              | `Dir id, "" -> (
                  page_folder t share id;
                  match sites with
                    | Some sites when share.site && not (preview_fetcher r) ->
                        site_response t sites ~token id
                    | _ -> share_page share)
              | `Dir id, "download" ->
                  live_folder t id;
                  zip_response t ~max_members:max_zip_members id share.filename
              | `Dir id, ("prepare" | "progress") ->
                  (* §A9.3: the archive is streamed, so it is always ready. *)
                  live_folder t id;
                  json (`Assoc [("state", `String "ready")])
              | `Dir id, "list" -> (
                  live_folder t id;
                  match
                    t.find id
                      (path_parts (Option.value ~default:"" (param "path")))
                  with
                    | `Folder f -> json (listing t f)
                    | _ -> refuse 404 "not found")
              | `Dir id, sub
                when sub = "p" || String.starts_with ~prefix:"p/" sub -> (
                  live_folder t id;
                  let parts =
                    url_path_parts (String.sub sub 1 (String.length sub - 1))
                  in
                  if parts = [] then refuse 400 "bad path";
                  match t.find id parts with
                    | `File m ->
                        file_response t r
                          ~name:(List.nth parts (List.length parts - 1))
                          ~inline:true m
                    | _ -> refuse 404 "not found")
              | `Dir id, "f" -> (
                  live_folder t id;
                  let parts =
                    path_parts (Option.value ~default:"" (param "path"))
                  in
                  if parts = [] then refuse 400 "bad path";
                  match t.find id parts with
                    | `File m ->
                        let name = List.nth parts (List.length parts - 1) in
                        if param "json" = Some "1" then
                          file_json t
                            ~url:
                              ("/s/" ^ token ^ "/f?path="
                              ^ pct_path (String.concat "/" parts))
                            ~name m
                        else
                          file_response t r ~name
                            ~inline:(param "dl" <> Some "1")
                            m
                    | _ -> refuse 404 "not found")
              | _ -> refuse 404 "not found"
          with Refused { status = 404; _ } when share.pending ->
            still_uploading ())
  with
    | Refused response -> response
    | Fail.E f ->
        Log.err "share: %s" f.reason;
        Server.text 500 "internal error"
