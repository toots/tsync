open Tsync_core

module Make (C : Engine_ctx.S) = struct
  include Import.Make (C)

  (* The run puts every target before it drops a source, so a file that is both
     would be dropped with its new content. *)
  let refuse_shared_files ~src ~dst rels =
    let sources = Hashtbl.create 64 in
    let note place = Hashtbl.replace sources place () in
    List.iter
      (fun rel -> Option.iter note (place_opt (Names.join src rel)))
      rels;
    List.iter
      (fun rel ->
        let target = Names.join dst rel in
        (* A target under a folder that is not there yet has no place. *)
        if
          Option.fold ~none:false ~some:(Hashtbl.mem sources) (place_opt target)
        then
          Fail.invalid ~op:"rsync"
            "%S is both a source and a target of this move" target)
      rels

  (* 05 §4.5: every domain fact read from the local tree after one arrival,
     every local one from the filesystem; each action runs on the facts its
     decision was made on. *)
  let rsync ?(narrate = Narrate.none) ?(cancelled = Fun.const false)
      ?(move = false) ?(dry_run = false) ~(src : Rsync_plan.endpoint)
      ~(dst : Rsync_plan.endpoint) () : Rsync_plan.report =
    List.iter
      (fun (e : Rsync_plan.endpoint) ->
        if e.side = Domain then Names.check_unreserved ~op:"rsync" e.path)
      [src; dst];
    let run = Bulk.run () in
    (* A paused domain has no arrival: a peer may have removed what its tree
       still shows. *)
    let stale = not (run_cycle ~push_now:false ()).arrived in
    let in_domain rel =
      match kind rel with
        | `Dir -> `Folder
        | `Absent -> `Missing
        | `File -> (
            (* A damaged file is one the domain does not hold (05 §4.2): it
               is uploaded again, as an import does. *)
              match local_file rel with
              | Some (Known m) when not (is_damaged (place_of rel)) -> `File m
              | _ -> `Missing)
    in
    let hash path cs =
      Fs.with_fd (Fs.openfile path [O_RDONLY]) (fun fd ->
          let size = (Unix.fstat fd).st_size in
          (* An empty file is one empty chunk, as its manifest has it. *)
          List.init (Chunking.manifest_count ~size ~cs) (fun i ->
              let len = Chunking.length ~size ~cs i in
              let buf = Bigstring.create len in
              let n = Fs.pread_full fd buf ~boff:0 ~len ~off:(i * cs) in
              Chunk_key.of_bigstring (Bigstring.sub buf ~off:0 ~len:n)))
    in
    let local_fact path ~(against : Manifest.t option) : Rsync_plan.local =
      match Unix.lstat path with
        | { st_kind = S_LNK; _ } -> Link (Unix.readlink path)
        | { st_kind = S_REG; _ } -> (
            match against with
              | Some m when m.link = None -> Hashed (hash path m.chunk_size)
              | _ -> Unhashed)
        | _ -> Unhashed
    in
    let local_path base rel =
      if rel = "" then base else Filename.concat base rel
    in
    let domain_path base rel = Names.join base rel in
    (* What a move needs to drop a source: a local file as it was read, and the
       manifest the domain was given for it. *)
    let drops_sources = move && (not dry_run) && dst.side = Domain in
    let drops_local = drops_sources && src.side = Local in
    let read_as : (string, Unix.stats) Hashtbl.t = Hashtbl.create 64 in
    let given : (string, Manifest.t) Hashtbl.t = Hashtbl.create 64 in
    let give rel m = if drops_sources then Hashtbl.replace given rel m in
    (* The source's entries, a folder before its content. *)
    let entries =
      match src.side with
        | Local -> (
            let rec walk rel acc =
              let path = local_path src.path rel in
              match Unix.lstat path with
                | { st_kind = S_DIR; _ } ->
                    let names =
                      Array.to_list (Sys.readdir path)
                      |> List.map (fun n ->
                          let dir =
                            try
                              (Unix.lstat (Filename.concat path n)).st_kind
                              = S_DIR
                            with Unix.Unix_error _ -> false
                          in
                          ((if dir then n ^ "/" else n), n))
                      |> List.sort compare
                    in
                    List.fold_left
                      (fun acc (_, n) -> walk (Names.join rel n) acc)
                      ((rel, `Local_dir) :: acc) names
                | { st_kind = S_REG | S_LNK; _ } as st ->
                    if drops_local then Hashtbl.replace read_as rel st;
                    (rel, `Local_file) :: acc
                | _ -> (rel, `Special) :: acc
                | exception Unix.Unix_error _ -> (rel, `Missing) :: acc
            in
            match List.rev (walk "" []) with [] -> [("", `Missing)] | l -> l)
        | Domain -> (
            match in_domain src.path with
              | `Missing -> [("", `Missing)]
              | `File m -> [("", `Key m)]
              | `Folder ->
                  let rec walk rel acc =
                    List.fold_left
                      (fun acc (e : entry) ->
                        let p = Names.join rel e.name in
                        if e.is_dir then walk p ((p, `Domain_dir) :: acc)
                        else (
                          (* An edit not uploaded yet is planned, to be listed
                             as skipped. *)
                            match in_domain (Names.join src.path p) with
                            | `File m -> (p, `Key m) :: acc
                            | _ -> (p, `Missing) :: acc))
                      acc
                      (list_children (Names.join src.path rel))
                  in
                  ("", `Domain_dir) :: List.rev (walk "" []))
    in
    let target_fact rel ~(against : Manifest.t option) : Rsync_plan.target =
      match dst.side with
        | Local -> (
            let path = local_path dst.path rel in
            match Unix.lstat path with
              | { st_kind = S_DIR; _ } -> Dir_at Local
              | _ -> File_at (local_fact path ~against, Fs.times path)
              | exception Unix.Unix_error (ENOENT, _, _) -> Absent Local)
        | Domain -> (
            match in_domain (domain_path dst.path rel) with
              | `Folder -> Dir_at Domain
              | `File m -> Key_at m
              | `Missing -> Absent Domain)
    in
    (* 01 §2.3: a local source would create the reserved root folder. *)
    if dst.side = Domain then
      List.iter
        (fun (rel, _) ->
          Names.check_unreserved ~op:"rsync" (domain_path dst.path rel))
        entries;
    if move && src.side = Domain && dst.side = Domain then
      refuse_shared_files ~src:src.path ~dst:dst.path
        (List.filter_map
           (function _, `Domain_dir -> None | rel, _ -> Some rel)
           entries);
    let total = List.length entries in
    let under dirs rel =
      List.exists (fun dir -> Names.is_under ~dir rel) dirs
    in
    (* 05 §4.5: an edit whose bytes the main has not received is not copied. *)
    let unpublished =
      if src.side <> Domain then []
      else
        List.filter_map
          (fun (p, (e : Tsync_checkout.Staged.edit)) ->
            if e.state = Owed then Some p else None)
          (Tsync_checkout.Staged.edits_under staged src.path)
        |> List.sort_uniq compare
    in
    let skipped_dirs = ref [] in
    let planned =
      List.mapi
        (fun i (rel, s) ->
          Cancel.check cancelled;
          if rel <> "" && under !skipped_dirs rel then
            (rel, Rsync_plan.Skip Under_skipped)
          else if
            List.exists
              (fun u ->
                let p = Names.join src.path rel in
                p = u || Names.is_under ~dir:p u || Names.is_under ~dir:u p)
              unpublished
            && match s with `Local_dir | `Domain_dir -> false | _ -> true
          then (rel, Rsync_plan.Skip Unpublished)
          else (
            Narrate.progress narrate
              ~fraction:(float i /. float (max 1 total))
              "comparing %d of %d: %s" (i + 1) total rel;
            let source : Rsync_plan.source =
              match s with
                | `Missing -> Missing
                | `Special -> Special
                | `Local_dir | `Domain_dir -> Dir
                | `Key m -> Key m
                | `Local_file ->
                    File (Unhashed, Fs.times (local_path src.path rel))
            in
            let target =
              target_fact rel
                ~against:(match source with Key m -> Some m | _ -> None)
            in
            let source : Rsync_plan.source =
              match (source, target) with
                | File (_, t), Key_at d ->
                    File
                      (local_fact (local_path src.path rel) ~against:(Some d), t)
                | File (_, t), _ ->
                    File (local_fact (local_path src.path rel) ~against:None, t)
                | s, _ -> s
            in
            let d = Rsync_plan.decide ~move source target in
            (match (source, d) with
              | Dir, Skip _ -> skipped_dirs := rel :: !skipped_dirs
              | _ -> ());
            (match (target, d) with
              | Key_at m, Identical -> give rel m
              | _ -> ());
            (rel, d)))
        entries
    in
    List.iter
      (fun p ->
        Narrate.say narrate
          "  %s has edits of this client not yet published: not copied" p)
      unpublished;
    let copied = ref 0 and identical = ref 0 and dirs = ref 0 in
    let skipped = ref [] and failed = ref [] and bytes = ref 0 in
    let done_ = Hashtbl.create 64 in
    let succeed rel n =
      incr copied;
      bytes := !bytes + n;
      Hashtbl.replace done_ rel ()
    in
    let fail rel reason =
      Narrate.say narrate "  %s failed: %s" rel reason;
      failed := (rel, reason) :: !failed
    in
    let blocked = ref [] in
    (* Whether [f] ran to its end. *)
    let attempt rel f =
      if rel <> "" && under !blocked rel then (
        fail rel "its folder could not be created";
        false)
      else if cancelled () then false
      else (
        try
          f ();
          true
        with
          | (Stop.Stopping | Rt.Cancelled) as e -> raise e
          | e ->
              fail rel (Printexc.to_string e);
              false)
    in
    let with_decision pred = List.filter (fun (_, d) -> pred d) planned in
    (* A move drops each source whose action ran. *)
    let drops () =
      List.filter
        (fun (rel, d) -> Rsync_plan.disposes ~move d && Hashtbl.mem done_ rel)
        planned
    in
    (* A change of times alone yields to a peer's deletion. *)
    let check_fresh (d : Rsync_plan.decision) =
      match d with
        | (Identical | Retime_in_domain _) when stale && dst.side = Domain ->
            Fail.raise_ Fail.Paused
              "the domain is paused and may no longer hold it, so it is kept"
        | _ -> ()
    in
    let drop_unchanged rel =
      let path = local_path src.path rel in
      if not (Bulk.unchanged (Hashtbl.find read_as rel) (Unix.lstat path)) then
        Fail.raise_ Fail.Local "it changed since it was read, so it is kept";
      Fs.unix_unlink path
    in
    (* The domain keeps no copy of what it was given, so until the commit the
       source may be the only one. *)
    let drop_local_source (rel, d) =
      ignore
        (attempt rel (fun () ->
             match
               Bulk.settled (domain_path dst.path rel) (Hashtbl.find given rel)
             with
               | `Uncommitted -> ()
               | `Committed ->
                   check_fresh d;
                   drop_unchanged rel
               | `Displaced ->
                   Fail.raise_ Fail.Local
                     "the domain does not hold it under this name, so it is \
                      kept"))
    in
    let drop_domain_source (rel, d) =
      let sp = domain_path src.path rel in
      ignore
        (attempt rel (fun () ->
             check_fresh d;
             delete sp;
             Bulk.note_file run sp))
    in
    (* A pending source may hold the only bytes of a chunk the main turns out
       to lack, and deleting it discards them: it waits for the commit. *)
    let holds_bytes (rel, _) =
      dst.side = Domain && Bulk.is_pending_file (domain_path src.path rel)
    in
    let awaited = ref [] in
    let both_committed (rel, _) =
      let m = Hashtbl.find given rel in
      Bulk.settled (domain_path dst.path rel) m = `Committed
      && Bulk.settled (domain_path src.path rel) m = `Committed
    in
    if not dry_run then (
      List.iter
        (fun (rel, (d : Rsync_plan.decision)) ->
          match d with
            | Skip s -> skipped := (rel, Rsync_plan.skip_name s) :: !skipped
            | Identical ->
                incr identical;
                (* It may be an earlier run's, still to be committed. *)
                if drops_sources then
                  ignore
                    (attempt rel (fun () ->
                         Bulk.note_file run (domain_path dst.path rel)));
                Hashtbl.replace done_ rel ()
            | _ -> ())
        planned;
      (* Folders first, so nothing lands under a folder that is not there. *)
      List.iter
        (fun (rel, _) ->
          ignore @@ attempt rel
          @@ fun () ->
          match dst.side with
            | Local ->
                Fs.mkdir_p (local_path dst.path rel);
                incr dirs
            | Domain -> (
                match Bulk.folder run (domain_path dst.path rel) with
                  | Ok _ -> incr dirs
                  | Error reason ->
                      blocked := rel :: !blocked;
                      fail rel reason))
        (with_decision (function Make_dir _ -> true | _ -> false));
      let upload rel tp path =
        let sent = ref 0 in
        give rel
          (Bulk.upload_file ~sent:(fun n -> sent := !sent + n) run tp path);
        succeed rel !sent
      in
      List.iter
        (fun (rel, d) ->
          let tp = domain_path dst.path rel in
          Narrate.progress narrate "copying into the domain: %s" tp;
          ignore
          @@ attempt rel (fun () ->
              match d with
                | Rsync_plan.Copy_manifest m | Retime_in_domain m ->
                    Bulk.install run tp m;
                    give rel m;
                    succeed rel 0
                | _ -> (
                    let path = local_path src.path rel in
                    match (Unix.lstat path, Bulk.local_symlinks ()) with
                      | { st_kind = S_LNK; _ }, `Skip ->
                          skipped := (rel, "symlinks are skipped") :: !skipped
                      | { st_kind = S_LNK; _ }, `Keep ->
                          give rel
                            (Bulk.install_link run tp
                               ~target:(Unix.readlink path)
                               ~times:(Fs.times path));
                          succeed rel 0
                      | { st_kind = S_LNK; _ }, `Follow -> (
                          match Unix.stat path with
                            | { st_kind = S_REG; _ } -> upload rel tp path
                            | _ | (exception Unix.Unix_error _) ->
                                skipped :=
                                  (rel, "a dangling symlink") :: !skipped)
                      | _ -> upload rel tp path)))
        (with_decision (function
          | Copy_manifest _ | Retime_in_domain _ | Upload _ -> true
          | _ -> false));
      (* Downloads into local files, whole or the differing chunks only. *)
      List.iter
        (fun (rel, d) ->
          let path = local_path dst.path rel in
          Narrate.progress narrate "copying out of the domain: %s" path;
          ignore
          @@ attempt rel (fun () ->
              match d with
                | Rsync_plan.Assemble ({ link = Some target; _ } : Manifest.t)
                  ->
                    (try Fs.unix_unlink path
                     with Unix.Unix_error (ENOENT, _, _) -> ());
                    Unix.symlink target path;
                    succeed rel 0
                | Assemble m ->
                    let tmp = Fs.temp_in (Filename.dirname path) in
                    Fun.protect
                      ~finally:(fun () -> Fs.unlink_quiet tmp)
                      (fun () ->
                        Fs.with_fd
                          (Fs.openfile ~perm:0o644 tmp
                             [O_WRONLY; O_CREAT; O_TRUNC])
                          (fun fd ->
                            for i = 0 to m.count - 1 do
                              let b = R.get_chunk (Manifest.key m i) in
                              Fs.pwrite_all fd b ~boff:0
                                ~len:(Bigstring.length b) ~off:(i * m.chunk_size)
                            done;
                            Fs.fsync fd);
                        Fs.set_times tmp (Manifest.times m);
                        Fs.unix_rename tmp path);
                    succeed rel m.size
                | Patch_local (m, indices) ->
                    let sent = ref 0 in
                    Fs.with_fd (Fs.openfile path [O_WRONLY]) (fun fd ->
                        List.iter
                          (fun i ->
                            let b = R.get_chunk (Manifest.key m i) in
                            sent := !sent + Bigstring.length b;
                            Fs.pwrite_all fd b ~boff:0 ~len:(Bigstring.length b)
                              ~off:(i * m.chunk_size))
                          indices;
                        Unix.ftruncate fd m.size;
                        Fs.fsync fd);
                    Fs.set_times path (Manifest.times m);
                    succeed rel !sent
                | Retime_local times ->
                    Fs.set_times path times;
                    succeed rel 0
                | _ -> ()))
        (with_decision (function
          | Assemble _ | Patch_local _ | Retime_local _ -> true
          | _ -> false));
      List.iter
        (fun (rel, d) ->
          let sp = domain_path src.path rel and tp = domain_path dst.path rel in
          ignore
            (attempt rel (fun () ->
                 match d with
                   | Rsync_plan.Rename_in_domain _ ->
                       rename ~src:sp ~dst:tp ~exclusive:false;
                       clear_damaged (place_of tp);
                       Bulk.note_file run sp;
                       Bulk.note_file run tp;
                       succeed rel 0
                   | _ -> ())))
        (with_decision (function Rename_in_domain _ -> true | _ -> false));
      if src.side = Domain then (
        let held, free = List.partition holds_bytes (drops ()) in
        List.iter drop_domain_source free;
        awaited := held;
        List.iter
          (fun (rel, _) -> Bulk.note_file run (domain_path src.path rel))
          held));
    let uncommitted = if dry_run then 0 else Bulk.await ~cancelled run in
    if drops_local then List.iter drop_local_source (drops ());
    let uncommitted =
      match List.filter both_committed !awaited with
        | [] -> uncommitted
        | committed ->
            List.iter drop_domain_source committed;
            Bulk.await ~cancelled run
    in
    {
      Rsync_plan.copied = !copied;
      identical = !identical;
      skipped = List.rev !skipped;
      dirs = !dirs;
      failed = List.rev !failed;
      bytes_moved = !bytes;
      planned;
      unpublished;
      uncommitted;
      cancelled = cancelled ();
    }
end
