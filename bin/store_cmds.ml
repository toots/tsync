open Cmdliner
open Tsync_core
open Tsync_gc
open Cli

(* 07 §2.5: the owner runs the job and streams its lines; Ctrl-C asks it to
   stop at its next unit boundary. *)
let print_status (s : Collector.status) =
  say "%s: %s; generation %s%s" s.collected
    (match s.record with
      | Absent -> "no run open"
      | Unreadable -> "a run record is present but unreadable"
      | Record r ->
          Printf.sprintf "run %s open in %s after %S" (Gc_record.run_name r)
            (Gc_record.phase_name r.phase)
            r.cursor)
    (match s.generation with
      | Some g ->
          string_of_int g
          ^ if g mod 2 = 1 then " (deletions on copies in flight)" else ""
      | None -> "unreadable")
    (if s.owed > 0 then
       Printf.sprintf ", %d deletion batches owed to copies" s.owed
     else "")

(* 07 §5.3: a date at local midnight. *)
let cutoff_of date =
  match String.split_on_char '-' date with
    | [y; m; d] -> (
        match
          (int_of_string_opt y, int_of_string_opt m, int_of_string_opt d)
        with
          | Some y, Some m, Some d ->
              fst
                (Unix.mktime
                   {
                     Unix.tm_year = y - 1900;
                     tm_mon = m - 1;
                     tm_mday = d;
                     tm_hour = 0;
                     tm_min = 0;
                     tm_sec = 0;
                     tm_wday = 0;
                     tm_yday = 0;
                     tm_isdst = false;
                   })
          | _ -> refuse "%s is not a date (YYYY-MM-DD)" date)
    | _ -> refuse "%s is not a date (YYYY-MM-DD)" date

(* The owner's working directory is not ours: the paths go absolute. *)
let absolute p =
  if Filename.is_relative p then Filename.concat (Sys.getcwd ()) p else p

let gc apply verify abort budget show_status copies expire_file expire_before
    name verbose =
  early @@ fun () ->
  match (expire_file, expire_before) with
    | Some _, Some _ -> refuse "--expire and --expire-before go one at a time"
    | (Some _, _ | _, Some _) when abort ->
        refuse "--abort puts chunks back; it expires nothing"
    | (Some _, _ | _, Some _) when show_status || copies <> None ->
        refuse
          "--expire and --expire-before go with a collection or its dry run"
    | Some file, None when not (Sys.file_exists file) ->
        refuse "%s: no such file" file
    | _ -> (
        let expire =
          match (expire_file, expire_before) with
            | Some file, _ -> Some (`Listed (absolute file))
            | None, Some date -> Some (`Before (cutoff_of date))
            | None, None -> None
        in
        match copies with
          | Some act -> run_job ?name verbose (Gc_copies act)
          | None when show_status ->
              set_verbose verbose;
              run (fun () ->
                  let config = config () in
                  let dom =
                    Tsync_domain.Domain.build ~owner:false config
                      (domain ?name config)
                  in
                  match Collector.status dom.composite with
                    | [] ->
                        fail
                          "no main of this domain is a filesystem store local \
                           to this host"
                    | l ->
                        List.iter print_status l;
                        0)
          | None ->
              run_job ?name verbose
                (Gc { apply; verify; abort; budget; expire }))

let apply_arg =
  Arg.(value & flag & info ["apply"] ~doc:"Act; without it, only report.")

let gc_cmd =
  let verify =
    Arg.(value & flag & info ["verify"] ~doc:"Re-hash the chunks examined.")
  and abort =
    Arg.(
      value & flag
      & info ["abort"] ~doc:"Abandon the open run, putting every chunk back.")
  and budget =
    Arg.(
      value
      & opt (some float) None
      & info ["budget"] ~docv:"SECONDS"
          ~doc:"Leave the run open after this long.")
  and show_status =
    Arg.(
      value & flag
      & info ["status"] ~doc:"Show the collection state; change nothing.")
  and copies =
    Arg.(
      value
      & vflag None
          [
            ( Some Tsync_owner.Jobs.Probe,
              info ["probe"]
                ~doc:"Check that each copy's bucket function is deployed." );
            ( Some Tsync_owner.Jobs.Outstanding,
              info ["outstanding"]
                ~doc:"List discard requests the copies have not consumed." );
            ( Some Tsync_owner.Jobs.Retry_outstanding,
              info ["retry-outstanding"]
                ~doc:
                  "Rewrite outstanding requests with the keys still to delete, \
                   firing them again." );
          ])
  and expire_file =
    Arg.(
      value
      & opt (some string) None
      & info ["expire"] ~docv:"FILE"
          ~doc:
            "Expire the versions an expiry list names within the run; without \
             --apply, report the space that frees.")
  and expire_before =
    Arg.(
      value
      & opt (some string) None
      & info ["expire-before"] ~docv:"DATE"
          ~doc:"As --expire, for every version older than DATE.")
  in
  cmd "gc"
    ~doc:"Collect chunks no file or version names (a dry run by default)."
    Term.(
      const gc $ apply_arg $ verify $ abort $ budget $ show_status $ copies
      $ expire_file $ expire_before $ domain_arg $ verbose)

let expire apply date from export name verbose =
  early @@ fun () ->
  match (date, from, export) with
    | Some _, Some _, _ -> refuse "expire takes a DATE or --from, not both"
    | None, None, _ -> refuse "expire needs a DATE or --from FILE"
    | None, Some _, Some _ -> refuse "--export needs a DATE"
    | Some _, None, Some _ when apply ->
        refuse "--export only lists; run --from FILE --apply to expire it"
    | Some date, None, export ->
        run_job ?name verbose
          (Expire
             {
               apply;
               expiry = `Before (cutoff_of date);
               export = Option.map absolute export;
             })
    | None, Some file, None ->
        if not (Sys.file_exists file) then refuse "%s: no such file" file
        else
          run_job ?name verbose
            (Expire { apply; expiry = `Listed (absolute file); export = None })

let expire_cmd =
  let date =
    Arg.(
      value
      & pos 0 (some string) None
      & info [] ~docv:"DATE" ~doc:"Remove what is older than this day.")
  and from =
    Arg.(
      value
      & opt (some string) None
      & info ["from"] ~docv:"FILE"
          ~doc:
            "Remove exactly the versions FILE lists, leaving the log and \
             shares alone.")
  and export =
    Arg.(
      value
      & opt (some string) None
      & info ["export"] ~docv:"FILE"
          ~doc:
            "Write the versions DATE would remove to FILE, to edit and give to \
             --from; nothing is removed.")
  in
  cmd "expire"
    ~doc:
      "Remove versions and shares older than DATE, and the log entries its \
       retention allows; or exactly the versions of a list."
    Term.(
      const expire $ apply_arg $ date $ from $ export $ domain_arg $ verbose)

let void_entry n name verbose = run_job ?name verbose (Void_entry { n })

let void_entry_cmd =
  let n =
    Arg.(
      required
      & pos 0 (some int) None
      & info [] ~docv:"N" ~doc:"The number of the log entry.")
  in
  cmd "void-entry"
    ~doc:
      "Make a log entry that no client can decode read as empty, so the \
       entries behind it are merged and projected."
    Term.(const void_entry $ n $ domain_arg $ verbose)

let data_integrity verify repair dry_run detail source name verbose =
  if verify && repair then (
    prerr_endline "tsync: --verify and --repair go one at a time";
    2)
  else
    run_job ?name verbose
      (Integrity
         { verify; repair; apply = repair && not dry_run; detail; source })

let data_integrity_cmd =
  let verify =
    Arg.(
      value & flag
      & info ["verify"]
          ~doc:
            "Have each copy's bucket function re-check every chunk, and follow \
             it until done.")
  and repair =
    Arg.(
      value & flag
      & info ["repair"]
          ~doc:
            "Rewrite corrupt chunks from a sound copy. Findings in the tree \
             are reported only.")
  and dry_run =
    Arg.(
      value & flag
      & info ["dry-run"] ~doc:"With --repair, report what it would do.")
  and detail = Arg.(value & flag & info ["detail"] ~doc:"List every finding.")
  and source =
    Arg.(
      value
      & opt (some string) None
      & info ["source"] ~docv:"MEMBER"
          ~doc:"Read sound copies of corrupt chunks from this member only.")
  in
  cmd "data-integrity"
    ~doc:"Check the domain's folder tree and chunks (exit 1 if unhealthy)."
    Term.(
      const data_integrity $ verify $ repair $ dry_run $ detail $ source
      $ domain_arg $ verbose)

let import src map only exclude force_rehash name verbose =
  early @@ fun () ->
  match (src, map) with
    | None, None -> refuse "DIR is required without --map"
    | _, Some _ when only <> [] || exclude <> [] ->
        refuse "--map takes no --only or --exclude"
    | _, Some m when not (Sys.file_exists m) -> refuse "%s does not exist" m
    | src, map ->
        let src = absolute (Option.value src ~default:".") in
        if not (Sys.file_exists src && Sys.is_directory src) then
          refuse "%s is not a directory" src
        else
          run_job ?name verbose
            (Import
               {
                 src;
                 only;
                 exclude;
                 force_rehash;
                 map = Option.map absolute map;
               })

let import_cmd =
  let src =
    Arg.(
      value
      & pos 0 (some string) None
      & info [] ~docv:"DIR"
          ~doc:
            "The directory whose content is imported; with $(b,--map), the \
             base of its relative local paths (default: the current \
             directory).")
  and map_file =
    Arg.(
      value
      & opt (some string) None
      & info ["map"] ~docv:"FILE"
          ~doc:
            "Import the files this map lists instead, one per line: \
             LOCAL_PATH, a tab, DOMAIN_PATH, and optionally a tab, MTIME_NS, a \
             tab, CREATED_NS (nanoseconds since the epoch, overriding the \
             file's own times).")
  and only =
    Arg.(
      value & opt_all string []
      & info ["only"] ~docv:"GLOB"
          ~doc:
            "Import only what matches, and everything under a matching folder.")
  and exclude =
    Arg.(
      value & opt_all string []
      & info ["exclude"] ~docv:"GLOB"
          ~doc:"Leave out what matches, by path or by name, at any depth.")
  and force_rehash =
    Arg.(
      value & flag
      & info ["force-rehash"]
          ~doc:"Upload and announce files the domain already has.")
  in
  cmd "import"
    ~doc:
      "Bring a local directory's content into the domain at the same relative \
       paths, or the files a map lists at its paths (exit 1 if any file \
       failed)."
    Term.(
      const import $ src $ map_file $ only $ exclude $ force_rehash $ domain_arg
      $ verbose)

(* 07 §5.2: a side is in a domain or local. *)
let rsync src dst move dry_run name verbose =
  early (fun () ->
      let config = config () in
      let side token =
        match Tsync_config.Domain_path.parse config token with
          | In_domain { domain; rel } -> (domain, true, rel)
          | Local path -> (None, false, path)
      in
      let sd, src_in_domain, src = side src
      and dd, dst_in_domain, dst = side dst in
      if not (src_in_domain || dst_in_domain) then
        refuse "one side must be in a domain (DOMAIN:PATH or :PATH)";
      match Tsync_config.Domain_path.agree ?name [sd; dd] with
        | Error e -> refuse "%s" e
        | Ok name ->
            run_job ?name verbose
              (Rsync { src; src_in_domain; dst; dst_in_domain; move; dry_run }))

let rsync_cmd =
  let src =
    Arg.(
      required
      & pos 0 (some string) None
      & info [] ~docv:"SRC" ~doc:"A local path, or DOMAIN:PATH in a domain.")
  and dst =
    Arg.(
      required
      & pos 1 (some string) None
      & info [] ~docv:"DST" ~doc:"A local path, or DOMAIN:PATH in a domain.")
  and move =
    Arg.(
      value & flag & info ["move"] ~doc:"Drop each source once it is copied.")
  and dry_run =
    Arg.(
      value & flag
      & info ["n"; "dry-run"] ~doc:"Print each decision; change nothing.")
  in
  cmd "rsync"
    ~doc:
      "Copy or move between a local path and a domain, or within a domain, \
       sending only what differs (exit 1 if anything failed)."
    Term.(const rsync $ src $ dst $ move $ dry_run $ domain_arg $ verbose)

(* 07 §2.5 read class: export changes no domain state, so it runs here,
   reading the stores. *)
let export args source jobs name verbose =
  match List.rev args with
    | [] ->
        prerr_endline "tsync: export needs a destination directory";
        2
    | dir :: rpaths ->
        set_verbose verbose;
        Tsync_owner.Owner.stop_on_signals
          ~second:(fun () ->
            prerr_endline "tsync: interrupted again; exiting now";
            Unix._exit 130)
          ();
        let dst =
          if Filename.is_relative dir then Filename.concat (Sys.getcwd ()) dir
          else dir
        in
        early @@ fun () ->
        let name, paths =
          match paths_in_domain ?name (List.rev rpaths) with
            | name, [] -> (name, [""])
            | named -> named
        in
        run (fun () ->
            let config = config () in
            let dom =
              Tsync_domain.Domain.build ~owner:false config
                (domain ?name config)
            in
            let module X =
              Tsync_sync.Export.Make
                ((val Tsync_domain.Domain.context ?reading_from:source
                        ?reading_at_most:jobs dom)) in
            (* 07 §5.3: a lone argument naming a domain path is a forgotten
               DIR, not a request for the whole domain. *)
            if rpaths = [] then (
              match Tsync_config.Domain_path.in_domain config dir with
                | Ok (domain, rel)
                  when (domain = None
                       || domain
                          = Some (Tsync_core.Domain_name.to_string dom.name))
                       && X.names_path rel ->
                    refuse
                      "export: %s is a path in %s; give a destination \
                       directory after it"
                      dir
                      (Tsync_core.Domain_name.to_string dom.name)
                | _ -> ());
            let r =
              X.export ~narrate:(Display.narrate ()) ~cancelled:Stop.requested
                ~cache_root:dom.cache_root ~dst paths
            in
            Display.clear ();
            say "exported %s (%s written), %d already there, %d failed%s"
              (Narrate.count r.exported "file")
              (Narrate.size r.bytes) r.already_there (List.length r.failed)
              (if r.cancelled then "; cancelled before the end" else "");
            List.iter (fun (d, why) -> say "  %s: %s" d why) r.failed;
            List.iter
              (fun p ->
                prerr_endline
                  ("tsync: " ^ p
                 ^ " has local changes not yet published; its published \
                    version was exported"))
              r.pending;
            if r.failed = [] && r.pending = [] && not r.cancelled then 0 else 1)

let export_cmd =
  let args =
    Arg.(
      non_empty & pos_all string []
      & info [] ~docv:"PATH... DIR"
          ~doc:
            "Domain paths to export (the whole domain when none), then the \
             directory.")
  and source =
    Arg.(
      value
      & opt (some string) None
      & info ["source"] ~docv:"MEMBER" ~doc:"Read from this member only.")
  and jobs =
    Arg.(
      value
      & opt (some int) None
      & info ["j"] ~docv:"N" ~doc:"Read at most N files at once.")
  in
  cmd "export"
    ~doc:
      "Write a domain's files to a local directory from the stores, resuming \
       an interrupted file (exit 1 on failures or on unpublished local \
       changes)."
    Term.(const export $ args $ source $ jobs $ domain_arg $ verbose)

let mirror source skip_chunks path name verbose =
  if skip_chunks && path <> None then (
    prerr_endline "tsync: --skip-chunks and --path go one at a time";
    2)
  else
    early (fun () ->
        let name, paths = paths_in_domain ?name (Option.to_list path) in
        run_job ?name verbose
          (Mirror { source; skip_chunks; path = List.nth_opt paths 0 }))

let mirror_cmd =
  let source =
    Arg.(
      value
      & opt (some string) None
      & info ["source"] ~docv:"MEMBER"
          ~doc:"Copy from this member; the first in role order by default.")
  and skip_chunks =
    Arg.(
      value & flag
      & info ["skip-chunks"]
          ~doc:
            "Everything but the chunks: manifests, folder markers, versions, \
             the log and the cursor. Allowed while a collection is open.")
  and path =
    Arg.(
      value
      & opt (some string) None
      & info ["path"] ~docv:"P"
          ~doc:"Only this file or folder, with every chunk it names.")
  in
  cmd "mirror"
    ~doc:
      "Copy what one member holds to the others; nothing is deleted on a \
       destination."
    Term.(const mirror $ source $ skip_chunks $ path $ domain_arg $ verbose)

let share path site expires token preview revoke clear name verbose =
  set_verbose verbose;
  early @@ fun () ->
  let name, paths = paths_in_domain ?name (Option.to_list path) in
  run (fun () ->
      let config = config () in
      let dom = domain ?name config in
      let ask req =
        Tsync_owner.Owner.request ~what:"tsync share" config dom req
      in
      match (revoke, clear, path) with
        | _ when preview <> None && (revoke <> None || clear || path <> None) ->
            fail
              "--preview, --revoke, --clear-cache and a path go one at a time"
        | Some _, true, _ | Some _, _, Some _ | _, true, Some _ ->
            fail "--revoke, --clear-cache and a path go one at a time"
        | _ when site && (preview <> None || revoke <> None || clear) ->
            fail "--site makes a link; it goes with a path alone"
        | None, false, None when preview <> None -> (
            match
              ask (Tsync_protocol.Protocol.Share_preview (Option.get preview))
            with
              | `Made ->
                  say "preview image made";
                  0
              | `Not_made why ->
                  say "no preview image: %s" why;
                  1)
        | Some s, false, None ->
            if ask (Tsync_protocol.Protocol.Share_revoke s) then (
              say "revoked";
              0)
            else (
              say "no share of %s holds that token"
                (Domain_name.to_string dom.name);
              1)
        | None, true, None ->
            let n, bytes = ask Tsync_protocol.Protocol.Share_clear_cache in
            say "%d cached share objects deleted (%s)" n (Narrate.size bytes);
            0
        | None, false, _ ->
            let rel = Option.value ~default:"" (List.nth_opt paths 0) in
            let r =
              ask
                (Tsync_protocol.Protocol.Share
                   { item = Rel rel; expires; token; site })
            in
            say "%s" r.url;
            prerr_endline ("expires " ^ Narrate.date r.expires);
            (* 07 §5.6: an owner makes the image in the background; a run that
               took ownership itself makes it before it exits. *)
            if not (Tsync_owner.Owner.served dom.name) then (
              if site then Tsync_share.Share.publish r.url;
              match ask (Tsync_protocol.Protocol.Share_preview r.url) with
                | `Made -> ()
                | `Not_made why -> Log.debug "share preview: %s" why
                | exception Fail.E f -> Log.debug "share preview: %s" f.reason);
            0)

let share_cmd =
  let path =
    Arg.(
      value
      & pos 0 (some string) None
      & info [] ~docv:"PATH"
          ~doc:"The file or folder to share; the whole domain when none.")
  and site =
    Arg.(
      value & flag
      & info ["site"]
          ~doc:
            "Share a folder as a static site: its pages open in the browser, \
             starting at its index.html.")
  and expires =
    Arg.(
      value
      & opt (some duration) None
      & info ["expires"] ~docv:"DUR"
          ~doc:"How long the link lives (7d by default).")
  and token =
    Arg.(
      value
      & opt (some string) None
      & info ["token"] ~docv:"HEX"
          ~doc:"Use this token, 32 to 128 lowercase hex characters.")
  and preview =
    Arg.(
      value
      & opt (some string) None
      & info ["preview"] ~docv:"TOKEN|URL"
          ~doc:
            "Make the preview image of a link of this domain again, and wait.")
  and revoke =
    Arg.(
      value
      & opt (some string) None
      & info ["revoke"] ~docv:"TOKEN|URL" ~doc:"Revoke a link of this domain.")
  and clear =
    Arg.(
      value & flag
      & info ["clear-cache"]
          ~doc:"Delete cached share downloads; links keep working.")
  in
  cmd "share"
    ~doc:"Create a public, expiring link to a file or folder (URL on stdout)."
    Term.(
      const share $ path $ site $ expires $ token $ preview $ revoke $ clear
      $ domain_arg $ verbose)

(* 07 §5.6 [versions]: a read command, from the store; [--revert] goes through
   the owner. *)
module Versions (C : Tsync_remote.Context.S) = struct
  module R = Tsync_remote.Remote.Make (C)
  module T = Tsync_remote.Tree.Make (C)
  module E = Tsync_gc.Expiry_list.Make (C)

  let manifest e = Manifest.decode (R.get_version e)
  let line e = say "%s" (Tsync_gc.Expiry_list.line e)

  let of_file path =
    Names.check_unreserved ~op:"versions" path;
    let parent = Names.parent_of path and leaf = Names.leaf_of path in
    let parts = List.filter (( <> ) "") (String.split_on_char '/' parent) in
    let folder =
      if parts = [] then Some Folder_id.root
      else (
        match T.find Folder_id.root parts with
          | `Folder id -> Some id
          | _ -> None)
    in
    match folder with
      | None -> fail "%s: no such folder" parent
      | Some id ->
          let versions = R.list_versions id leaf in
          if versions = [] then say "%s has no saved versions" path;
          List.iter
            (fun (ns, e) ->
              match manifest e with
                | Some m -> line (E.entry ~folder:parent ~ns m)
                | None -> line { ns; size = None; path })
            versions;
          0

  type gone = { folder : Folder_id.t; ns : int64; last : Manifest.t }

  (* The files with saved versions and no manifest, reserved ones included. *)
  let gone ?folder () =
    List.filter_map
      (fun (group, versions) ->
        match (E.group_folder group, versions) with
          | Some folder, (ns, e) :: _ -> (
              match manifest e with
                | Some last when R.head_slot folder last.name = None ->
                    Some { folder; ns; last }
                | _ -> None)
          | _ -> None)
      (R.all_versions ?folder ())

  let deleted () =
    let found =
      List.filter_map
        (fun { folder; ns; last } ->
          match E.folder_path folder with
            | Some dir when Names.is_reserved (Names.join dir last.name) -> None
            | folder -> Some (E.entry ?folder ~ns last))
        (gone ())
    in
    say "%s with saved versions"
      (Narrate.count (List.length found) "deleted file");
    List.iter line
      (List.sort
         (fun (a : Tsync_gc.Expiry_list.entry) b -> Int64.compare b.ns a.ns)
         found);
    0
end

let versions path revert version name verbose =
  set_verbose verbose;
  early @@ fun () ->
  let name, paths = paths_in_domain ?name (Option.to_list path) in
  let path = List.nth_opt paths 0 in
  run (fun () ->
      let config = config () in
      match (revert, path) with
        | true, None -> fail "--revert needs the PATH of a file"
        | true, Some path ->
            Tsync_owner.Owner.request ~what:"tsync versions --revert" config
              (domain ?name config)
              (Tsync_protocol.Protocol.Revert { item = Rel path; version });
            say "%s is back at %s" path
              (match version with
                | Some ns -> Narrate.date (Int64.to_float ns /. 1e9)
                | None -> "its latest saved version");
            0
        | false, _ -> (
            let dom =
              Tsync_domain.Domain.build ~owner:false config
                (domain ?name config)
            in
            let module V = Versions ((val Tsync_domain.Domain.context dom)) in
            match path with Some p -> V.of_file p | None -> V.deleted ()))

let versions_cmd =
  let path = Arg.(value & pos 0 (some string) None & info [] ~docv:"PATH")
  and revert =
    Arg.(
      value & flag & info ["revert"] ~doc:"Put a saved version of PATH back.")
  and version =
    Arg.(
      value
      & opt (some int64) None
      & info ["version"] ~docv:"TS"
          ~doc:"The version to put back, as listed; the latest by default.")
  in
  cmd "versions"
    ~doc:
      "List a file's saved versions, or every deleted file; --revert puts one \
       back."
    Term.(const versions $ path $ revert $ version $ domain_arg $ verbose)

(* 07 §5.3 [ls]: an advisory answer from the files an owner replaces atomically
   (07 §2.2), so it asks no owner and writes nothing. *)
module Listing = struct
  open Tsync_checkout

  type row = { name : string; is_dir : bool; text : string }

  let folder name =
    { name; is_dir = true; text = Printf.sprintf "dir    %s/" name }

  let file name ~size availability =
    let state =
      match availability with
        | `Online_only -> "online-only"
        | `Cached -> "cached"
        | `Pinned until when until = Float.infinity -> "pinned forever"
        | `Pinned until -> "pinned until " ^ Narrate.date until
    in
    {
      name;
      is_dir = false;
      text = Printf.sprintf "%s  %s  %d bytes" state name size;
    }

  (* Only what [Cache.availability] reads: the bodies' place and their size. *)
  let cache ~cache_root (dom : Tsync_config.Config.domain) =
    let no_store _ = Fail.invalid "ls reads no content" in
    Cache.create ~cache_root ~domain:dom.name
      ~cc:
        (Option.value ~default:Cache.default_cache_chunk_size
           dom.cache_chunk_size)
      ~fast:(fun () -> false)
      ~get_whole:no_store
      ~get_range:(fun ck _ _ -> no_store ck)
      ~cap:None

  (* The staged edits are read first: an edit published in between is then in
     the mirror. [Unknown] keeps the mirror from recording a detected kind. *)
  let rows ~cache_root (dom : Tsync_config.Config.domain) mirror path =
    let edits =
      List.map
        (fun (p, e) -> (Names.leaf_of p, e))
        (Staged.edits_in (Staged.create ~cache_root dom.name) path)
    in
    let cache = cache ~cache_root dom in
    let published =
      List.filter_map
        (fun (c : Mirror.child) ->
          match c.kind with
            | `Dir _ -> Some (folder c.name)
            | `File _ when List.mem_assoc c.name edits -> None
            | `File m ->
                Some (file c.name ~size:m.size (Cache.availability cache m)))
        (Mirror.list mirror path)
    in
    List.map
      (fun (name, (e : Staged.edit)) -> file name ~size:e.size `Cached)
      edits
    @ published

  let visible path name = not (Names.is_reserved (Names.join path name))

  let by_name a b =
    compare (String.lowercase_ascii a, a) (String.lowercase_ascii b, b)
end

let ls path deleted name verbose =
  set_verbose verbose;
  early @@ fun () ->
  let name, paths = paths_in_domain ?name (Option.to_list path) in
  let path = Option.value ~default:"" (List.nth_opt paths 0) in
  run (fun () ->
      let open Tsync_checkout in
      if not (Names.valid_path path) then
        fail "%S is not a path in a domain" path;
      Names.check_unreserved ~op:"ls" path;
      let config = config () in
      let dom = domain ?name config in
      let cache_root = Tsync_config.Paths.cache_root () in
      let mirror = Mirror.create ~kind:Name_kind.Unknown ~cache_root dom.name in
      let is_staged () =
        Staged.holds (Staged.create ~cache_root dom.name) path
      in
      (match Mirror.kind mirror path with
        | `Dir -> ()
        | `Absent when not (is_staged ()) -> fail "%s: no such folder" path
        | `File | `Absent -> fail "%s is a file; ls lists a folder" path);
      let rows =
        Listing.rows ~cache_root dom mirror path
        |> List.filter (fun (r : Listing.row) -> Listing.visible path r.name)
        |> List.sort (fun (a : Listing.row) (b : Listing.row) ->
            Listing.by_name a.name b.name)
      in
      List.iter (fun (r : Listing.row) -> say "%s" r.text) rows;
      (* A file made again here and not yet published has no manifest in the
         store either. *)
      let is_here name =
        List.exists
          (fun (r : Listing.row) -> r.name = name && not r.is_dir)
          rows
      in
      (match Mirror.folder_id mirror path with
        | Some folder when deleted ->
            let dom = Tsync_domain.Domain.build ~owner:false config dom in
            let module V = Versions ((val Tsync_domain.Domain.context dom)) in
            V.gone ~folder ()
            |> List.map (fun (g : V.gone) -> g.last.name)
            |> List.filter (fun name ->
                Listing.visible path name && not (is_here name))
            |> List.sort Listing.by_name
            |> List.iter (say "deleted  %s")
        | None when deleted ->
            fail
              "%s: this client has not resolved its folder; run 'tsync sync \
               --full'"
              path
        | _ -> ());
      0)

let ls_cmd =
  let path =
    Arg.(
      value
      & pos 0 (some string) None
      & info [] ~docv:"PATH"
          ~doc:"The folder to list; the top of the domain when none.")
  and deleted =
    Arg.(
      value & flag
      & info ["deleted"]
          ~doc:"Also list the folder's deleted files that have saved versions.")
  in
  cmd "ls"
    ~doc:
      "List a folder of the domain as this machine knows it, and whether each \
       file's content is here."
    Term.(const ls $ path $ deleted $ domain_arg $ verbose)

(* 07 §5.3: each path is one bulk request to the owner; a failed path does not
   stop the others. *)
let cache evict fetch keep paths name verbose =
  set_verbose verbose;
  match (evict, fetch) with
    | true, true | false, false ->
        prerr_endline "tsync: cache needs one of --evict and --fetch";
        2
    | _ when keep <> None && evict ->
        prerr_endline "tsync: --keep goes with --fetch";
        2
    | _ ->
        early @@ fun () ->
        let name, rels = paths_in_domain ?name paths in
        run (fun () ->
            let config = config () in
            let dom = domain ?name config in
            let shown rel =
              if rel = "" then Domain_name.to_string dom.name else rel
            in
            let one rel =
              match
                Tsync_owner.Owner.request ~bulk:true ~what:"tsync cache" config
                  dom
                  (if evict then Tsync_protocol.Protocol.Evict (Rel rel)
                   else Restore { item = Rel rel; keep })
              with
                | (r : Tsync_protocol.Protocol.counted) ->
                    say "%s: %s %s%s" (shown rel)
                      (Narrate.count r.succeeded "file")
                      (if evict then "online only"
                       else if keep = Some Float.infinity then "kept offline"
                       else "available offline")
                      (if r.failed > 0 then
                         Printf.sprintf ", %d failed" r.failed
                       else "");
                    r.failed = 0
                | exception (Fail.E _ as e) ->
                    prerr_endline
                      ("tsync: " ^ shown rel ^ ": " ^ (Fail.classify e).reason);
                    false
            in
            if List.for_all Fun.id (List.map one rels) then 0 else 1)

let keep_duration =
  let parse, print = Arg.(conv_parser duration, conv_printer duration) in
  Arg.conv
    ( (function "forever" -> Ok Float.infinity | s -> parse s),
      fun f k ->
        if k = Float.infinity then Format.pp_print_string f "forever"
        else print f k )

let cache_cmd =
  let evict =
    Arg.(
      value & flag
      & info ["evict"]
          ~doc:
            "Make the paths online only: drop their content from this machine.")
  and fetch =
    Arg.(
      value & flag
      & info ["fetch"]
          ~doc:
            "Make the paths available offline: download and keep their content.")
  and keep =
    Arg.(
      value
      & opt (some keep_duration) None
      & info ["keep"] ~docv:"DUR"
          ~doc:
            "With --fetch, how long the content is kept (10d by default); \
             $(b,forever) keeps it, and files that arrive beneath it later, \
             until it is evicted.")
  and paths =
    Arg.(
      non_empty & pos_all string []
      & info [] ~docv:"PATH"
          ~doc:"Files or folders of the domain; a folder covers its subtree.")
  in
  cmd "cache"
    ~doc:
      "Make files online only or available offline on this machine (exit 1 if \
       any failed)."
    Term.(const cache $ evict $ fetch $ keep $ paths $ domain_arg $ verbose)

let cmds =
  [
    ls_cmd;
    cache_cmd;
    versions_cmd;
    gc_cmd;
    expire_cmd;
    void_entry_cmd;
    data_integrity_cmd;
    import_cmd;
    rsync_cmd;
    export_cmd;
    mirror_cmd;
    share_cmd;
  ]
