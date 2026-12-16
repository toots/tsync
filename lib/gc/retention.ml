open Tsync_core
open Tsync_store
open Tsync_remote

type counts = {
  versions_deleted : int;
  log_deleted : int;
  shares_deleted : int;
}

type report = {
  counts : counts;
  deleted : Key.t list;
  unparseable_shares : Key.t list;
  cancelled : bool;
}

(* §4.1: a filesystem store keeps the directories of a group whose versions
   all expired; a snapshot racing the removal retries its write once. *)
let remove_empty_groups composite keys =
  let rmdir p = try Unix.rmdir p with Unix.Unix_error _ -> () in
  List.iter
    (fun (m : Composite.member) ->
      Option.iter
        (fun root ->
          List.sort_uniq String.compare
            (List.map (fun k -> Filename.dirname (Local_path.path root k)) keys)
          |> List.iter (fun group ->
              rmdir group;
              rmdir (Filename.dirname group)))
        m.store.local_path)
    (Composite.members composite)

type listed = { versions_deleted : int; cancelled : bool }

module Make (C : Context.S) = struct
  let d = C.domain
  let store = C.store
  let remove_empty_groups = remove_empty_groups C.composite

  (* §4.3: each member holding shares, since a share may sit on a copy alone;
     copies behind the write guard, archives never. *)
  let shares_on ~apply ~cancelled ~now ~cutoff (m : Composite.member) =
    match
      if m.role <> Main then Composite.guard C.composite m "expire shares"
    with
      | exception ((Stop.Stopping | Rt.Cancelled) as e) -> raise e
      | exception e -> Error (Printexc.to_string e)
      | () ->
          let st = m.store in
          let listing =
            Cancel.race cancelled (fun () -> st.list_prefix Key.shares)
          in
          let listed = Hashtbl.create (List.length listing) in
          List.iter
            (fun (e : Store.entry) -> Hashtbl.replace listed e.key e)
            listing;
          let bad = ref [] in
          let aged (e : Store.entry) = e.last_modified < cutoff in
          (* A build record is rewritten at each checkpoint: while it is young,
             its build is still being resumed. *)
          let build_left token =
            match
              Option.bind (Key.share_build d token) (Hashtbl.find_opt listed)
            with
              | Some record -> aged record
              | None -> true
          in
          let by_age (e : Store.entry) kind token =
            match kind with
              | `Download | `File | `Build -> aged e
              | `Build_object -> aged e && build_left token
              | `Preview | `Site -> false
          in
          let cached e = Key.cache_artifact d (Key.to_string e.Store.key) in
          (* A listener lists no manifest: a share not listed is asked. *)
          let alive = Hashtbl.create 16 in
          let share_alive token =
            let key = Option.get (Key.share token) in
            Hashtbl.mem listed key
            ||
              match Hashtbl.find_opt alive token with
              | Some held -> held
              | None ->
                  Cancel.check cancelled;
                  let held =
                    match st.head_opt key with
                      | Some _ -> true
                      | None -> false
                      | exception ((Stop.Stopping | Rt.Cancelled) as e) ->
                          raise e
                      | exception Fail.E _ -> true
                  in
                  Hashtbl.replace alive token held;
                  held
          in
          (* §4.3: an artifact goes with its share, a download, a file or a
             build also by age, anything else of the cache by age alone. *)
          let in_cache e =
            match cached e with
              | Some (kind, token) when by_age e kind token -> [e.key]
              | Some (_, token) -> if share_alive token then [] else [e.key]
              | None -> if aged e then [e.key] else []
          in
          (* An expired share's artifacts, but for those already doomed by
             age. *)
          let artifacts_of token =
            List.filter_map
              (fun (a : Store.entry) ->
                match cached a with
                  | Some (kind, t)
                    when String.equal t token && not (by_age a kind t) ->
                      Some a.key
                  | _ -> None)
              listing
          in
          let manifest (e : Store.entry) =
            Cancel.check cancelled;
            match st.get_opt e.key with
              | None -> []
              | Some b -> (
                  match
                    Gc_plan.share ~domain:d ~now (Bigstring.to_string b)
                  with
                    | Expired -> e.key :: artifacts_of (Key.leaf e.key)
                    | Unparseable ->
                        bad := e.key :: !bad;
                        []
                    | Kept | Other_domain -> [])
          in
          (* Before caches had a domain, every artifact sat directly in the
             cache: rebuildable, whichever domain built it. *)
          let flat e = if aged e then [e.key] else [] in
          let doomed_entry (e : Store.entry) =
            let name = Key.to_string e.key in
            if Key.under (Key.share_cache_of d) e.key then in_cache e
            else if Key.share_cache_domain name <> None then []
            else if Key.under Key.share_cache e.key then flat e
            else if String.ends_with ~suffix:".data" name then flat e
            else manifest e
          in
          let doomed = List.concat_map doomed_entry listing in
          let deleted = ref [] in
          if apply then
            ignore
              (Cancel.batches cancelled
                 (fun batch ->
                   st.delete_multi batch;
                   deleted := List.rev_append batch !deleted)
                 doomed)
          else deleted := List.rev doomed;
          Ok (List.rev !deleted, !bad)

  let expire ?(narrate = Narrate.none) ?(apply = false)
      ?(cancelled = Fun.const false) ?(now = Unix.gettimeofday ()) ~cutoff () =
    let nr = narrate in
    Narrate.say nr "expiring %s: versions, log and shares older than %s%s"
      (Domain_name.to_string d) (Narrate.date cutoff)
      (if apply then "" else " (dry run: nothing is deleted)");
    let deleted = ref [] in
    let delete keys =
      if not apply then deleted := List.rev_append keys !deleted
      else
        ignore
          (Cancel.batches cancelled
             (fun batch ->
               store.delete_multi batch;
               deleted := List.rev_append batch !deleted)
             keys)
    in
    (* A cancelled expiry skips what is left, phase by phase. *)
    let count f =
      let before = List.length !deleted in
      if not (cancelled ()) then f ();
      List.length !deleted - before
    in
    let unparseable = ref [] in
    let versions_deleted =
      count (fun () ->
          let expired =
            Gc_plan.versions ~cutoff
              (List.map
                 (fun (e : Store.entry) -> e.key)
                 (Cancel.race cancelled (fun () ->
                      store.list_prefix (Key.versions d))))
          in
          Narrate.say nr "  versions: %s older than %s"
            (Narrate.count (List.length expired) "version")
            (Narrate.date cutoff);
          delete expired;
          if apply then remove_empty_groups expired)
    in
    let listed prefix =
      Cancel.race cancelled (fun () -> store.list_prefix prefix)
    in
    let passed = ref None in
    let log_deleted =
      count (fun () ->
          let log = Log_store.create d store in
          let tree_head = Log_store.tree_head log in
          passed := Some tree_head;
          let entries = listed (Key.log d) in
          (* publication §4.9, gc A9: an entry's age is told by the store's
             own times, the newest entry's against its own, never by this
             host's clock. *)
          let now =
            List.fold_left
              (fun newest (e : Store.entry) -> max newest e.last_modified)
              0. entries
          in
          let doomed =
            Gc_plan.log ~now ~retention:Log_store.retention ~tree_head
              (List.map
                 (fun (e : Store.entry) -> (e.key, e.last_modified))
                 entries)
          in
          Narrate.say nr
            "  log: %d of %s at or below the tree head (%d) and older than %s"
            (List.length doomed)
            (Narrate.count ~plural:"entries are" (List.length entries)
               "entry is")
            tree_head
            (Narrate.date (now -. Log_store.retention));
          delete doomed)
    in
    let (_ : int) =
      count (fun () ->
          Option.iter
            (fun tree_head ->
              delete
                (Gc_plan.takeovers ~tree_head
                   (List.map
                      (fun (e : Store.entry) -> e.key)
                      (listed (Key.takeovers d)))))
            !passed)
    in
    let shares_deleted =
      count (fun () ->
          let seen = Hashtbl.create 16 in
          List.iter
            (fun (m : Composite.member) ->
              if not (cancelled ()) then (
                match shares_on ~apply ~cancelled ~now ~cutoff m with
                  | Error reason ->
                      Log.warn "shares on %s not expired: %s" m.name reason
                  | Ok (keys, bad) ->
                      Narrate.say nr "  shares on %s: %s and stale artifacts%s"
                        m.name
                        (Narrate.count (List.length keys) "expired share")
                        (if bad = [] then ""
                         else
                           Printf.sprintf "; %d unparseable, left in place"
                             (List.length bad));
                      List.iter
                        (fun k ->
                          if not (Hashtbl.mem seen k) then (
                            Hashtbl.replace seen k ();
                            deleted := k :: !deleted))
                        keys;
                      List.iter
                        (fun k ->
                          if not (List.exists (Key.equal k) !unparseable) then
                            unparseable := k :: !unparseable)
                        bad))
            (List.filter
               (fun (m : Composite.member) -> m.role <> Read_only)
               (Composite.members C.composite)))
    in
    {
      counts = { versions_deleted; log_deleted; shares_deleted };
      deleted = List.rev !deleted;
      unparseable_shares = !unparseable;
      cancelled = cancelled ();
    }

  let expire_listed ?(narrate = Narrate.none) ?(apply = false)
      ?(cancelled = Fun.const false) keys =
    Narrate.say narrate "expiring %s: %s from a list%s"
      (Domain_name.to_string d)
      (Narrate.count (List.length keys) "version")
      (if apply then "" else " (dry run: nothing is deleted)");
    if not apply then { versions_deleted = List.length keys; cancelled = false }
    else (
      let deleted = ref 0 in
      let outcome =
        Cancel.batches cancelled
          (fun batch ->
            store.delete_multi batch;
            remove_empty_groups batch;
            deleted := !deleted + List.length batch)
          keys
      in
      { versions_deleted = !deleted; cancelled = outcome = `Cancelled })
end
