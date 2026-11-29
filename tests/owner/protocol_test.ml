(* Every request and reply of the hand-written codec reads back as written. *)
open Tsync_protocol.Protocol

type case = Case : 'a request * 'a -> case

let row : row =
  {
    ref_ = "i:6c1e0b9a2f4d47e8a3b5c7d9e1f20384";
    parent_ref = "d:9f3a";
    name = "big.txt";
    kind = `File;
    size = 24;
    times =
      { mtime = 1_400_000_000_000_000_000; created = 1_300_000_000_000_000_000 };
    etag = "1294bbe85c2f380b";
    is_uploaded = true;
    content_id = Some "1294bbe85c2f380b";
    symlink_target = None;
    read_only = false;
    availability = Some (Pinned 1500000000.);
  }

let dir =
  {
    row with
    ref_ = "d:9f3a";
    kind = `Dir;
    availability = None;
    content_id = None;
  }

let at = { parent_ref = "d:9f3a"; name = "big.txt" }

let cases =
  [
    Case (Ping, ());
    Case (Stat (Ref "f:9f3a/big.txt"), row);
    Case (Stat (Rel "docs/big.txt"), row);
    Case
      ( List_dir
          { dir = Ref "d:9f3a"; after = Some "a"; limit = Some 2; pull = `Auto },
        {
          items = [row; dir];
          next = Some "big.txt";
          unnamed = 1;
          pulled_at = Some 1700000000.;
          outdated = true;
          offline = true;
        } );
    Case (Cursor, "1756600000000|0001756600000-abc");
    Case (List_all { after = None; limit = Some 2 }, Walk_stale);
    Case
      ( List_all { after = Some "1700000000000:42"; limit = None },
        Listed
          {
            items = [row; dir];
            next = Some "1700000000000:99";
            unnamed = 0;
            pulled_at = None;
            outdated = false;
            offline = false;
          } );
    Case (Changes_since { anchor = "1|"; limit = None }, Stale);
    Case
      ( Changes_since { anchor = "1|"; limit = Some 10 },
        Changes
          {
            cursor = "1|0001756600000-abc";
            more = true;
            unnamed = 2;
            ops =
              [
                Put_op
                  {
                    ref_ = row.ref_;
                    parent_ref = "d:9f3a";
                    name = "big.txt";
                    item = Some row;
                  };
                Delete_op
                  { ref_ = row.ref_; parent_ref = "d:9f3a"; name = "big.txt" };
                Mkdir_op
                  {
                    ref_ = "d:9f3a";
                    parent_ref = "root";
                    name = "d";
                    item = None;
                  };
                Rmdir_op
                  {
                    id = "9f3a";
                    ref_ = "d:9f3a";
                    parent_ref = "root";
                    name = "d";
                  };
                Rename_op
                  {
                    is_dir = false;
                    id = None;
                    src_ref = row.ref_;
                    src_parent_ref = "root";
                    ref_ = row.ref_;
                    parent_ref = "d:9f3a";
                    name = "big.txt";
                    item = Some row;
                  };
              ];
          } );
    Case
      ( Ensure_cached { item = Ref "f:9f3a/big.txt"; dest = "/tmp/x" },
        { local_path = "/tmp/x"; item = row } );
    Case (Stat (Child at), { row with read_only = true });
    Case
      ( Fetch_range
          { item = Rel "big.txt"; dest = "/tmp/y"; offset = 4; length = 8 },
        { local_path = "/tmp/y"; offset = 4; length = 8; item = row } );
    Case
      (Download_progress (Rel "big.txt"), Active { downloaded = 3; total = 9 });
    Case (Create { at; exclusive = true }, row);
    Case
      ( Write
          {
            at = Child at;
            staging = "/tmp/s";
            created = Some 1_200_000_000_000_000_000;
            base = Some "abcd";
            exclusive = false;
            aside = true;
            await = true;
          },
        {
          size = 24;
          times =
            {
              mtime = 1_400_000_000_000_000_000;
              created = 1_300_000_000_000_000_000;
            };
          item = row;
          aside = Some { row with name = "big (conflicted copy).txt" };
        } );
    Case
      ( Write
          {
            at = Ref row.ref_;
            staging = "/tmp/s";
            created = None;
            base = None;
            exclusive = false;
            aside = false;
            await = false;
          },
        { size = 24; times = row.times; item = row; aside = None } );
    Case
      ( Set_times
          {
            item = Ref row.ref_;
            mtime = 1_400_000_000_000_000_001;
            created = Some 1_300_000_000_000_000_001;
          },
        row );
    Case (Set_times { item = Rel "big.txt"; mtime = 7; created = None }, row);
    Case
      ( Mkdir { at; exclusive = false; aside = true },
        { item = dir; aside = Some { dir with name = "d (conflicted copy)" } }
      );
    Case
      ( Mkdir { at; exclusive = true; aside = false },
        { item = dir; aside = None } );
    Case
      ( Symlink { at; link_target = "../x"; exclusive = true },
        {
          row with
          kind = `Symlink;
          symlink_target = Some "../x";
          availability = None;
          content_id = None;
        } );
    Case
      ( Rename { src = "f:1/a"; at; noreplace = true; dst_seen = None },
        { item = row; aside = None } );
    Case
      ( Rename
          {
            src = "f:1/a";
            at;
            noreplace = false;
            dst_seen = Some (`Version "abcd");
          },
        {
          item = row;
          aside = Some { row with name = "x (conflicted copy).txt" };
        } );
    Case
      ( Rename { src = "f:1/a"; at; noreplace = false; dst_seen = Some `Nothing },
        {
          item = row;
          aside = Some { row with name = "x (conflicted copy).txt" };
        } );
    Case (Delete { item = Ref "f:9f3a/big.txt"; base = None }, `Deleted);
    Case (Delete { item = Rel "big.txt"; base = Some "abcd" }, `Kept);
    Case (Rmdir (Ref "d:9f3a"), ());
    Case (Evict (Ref "root"), { succeeded = 3; failed = 1 });
    Case
      ( Restore { item = Ref "root"; keep = Some 60. },
        { succeeded = 2; failed = 0 } );
    Case
      ( Restore { item = Rel "notes"; keep = Some Float.infinity },
        { succeeded = 2; failed = 0 } );
    Case (Revert { item = Rel "a.txt"; version = None }, ());
    Case
      ( Revert
          {
            item = Ref "i:6c1e0b9a2f4d47e8a3b5c7d9e1f20384";
            version = Some 1759140000500000000L;
          },
        () );
    Case (Full_resync, ());
    Case
      ( Sync { full = true },
        { arrival = `State (12, 3); changed = 4; committed = 1; pending = 0 } );
    Case
      ( Sync { full = false },
        { arrival = `Entries 5; changed = 7; committed = 0; pending = 2 } );
    Case
      ( Job
          {
            job =
              Gc
                {
                  apply = true;
                  verify = false;
                  abort = false;
                  budget = Some 60.;
                  expire = Some (`Listed "/tmp/old.txt");
                };
            narrate = true;
          },
        0 );
    Case (Job { job = Void_entry { n = 7 }; narrate = false }, 1);
    Case (Job { job = Gc_copies Probe; narrate = false }, 0);
    Case
      ( Share
          {
            item = Rel "docs/a.txt";
            expires = Some 3600.;
            token = None;
            site = false;
          },
        { url = "https://s.example/d/0123"; expires = 1790000000. } );
    Case
      ( Share
          {
            item = Ref "i:6c1e0b9a2f4d47e8a3b5c7d9e1f20384";
            expires = None;
            token = Some (String.make 32 'a');
            site = true;
          },
        { url = "https://s.example/d/aaaa"; expires = 1790000000. } );
    Case (Share_revoke "https://s.example/d/0123", true);
    Case (Share_clear_cache, (3, 4096));
    Case (Cancel 3, true);
    Case (Cancel 4, false);
    Case (Retry, 4);
    Case (Poll, ());
    Case (Notify_reset, 2);
    Case
      ( Status,
        {
          domain = "docs";
          read_only = false;
          paused = true;
          pending_uploads = 3;
          pending_downloads = 1;
          uploading =
            [
              {
                name = "a.mkv";
                rel = "v/a.mkv";
                bytes = 0;
                size = 9;
                seconds = 1.;
                rate = 0.;
              };
            ];
          downloading =
            [
              {
                name = "b.mkv";
                rel = "b.mkv";
                bytes = 4;
                size = 8;
                seconds = 2.;
                rate = 2.;
              };
            ];
          pending_bytes = 9;
          failing = Some "this domain is read-only";
          subscribers = 2;
          unnamed = 1;
          traffic =
            { up_bytes = 10; up_rate = 1.5; down_bytes = 4; down_rate = 2. };
          mount = Some "/m";
          extensions = ["totp"];
          settings_learned = true;
          new_machines = ["laptop"];
          vault_backup_overdue = true;
        } );
    Case (Pause false, false);
    Case (Stop, ());
  ]

let () =
  List.iter
    (fun (Case (req, reply)) ->
      let wire = encode ~domain:"docs" req in
      let again =
        match decode wire with Request r -> encode ~domain:"docs" r
      in
      let back =
        decode_reply req
          (Yojson.Safe.from_string
             (Yojson.Safe.to_string (encode_reply req reply)))
      in
      Printf.printf "%-17s request %s, reply %s\n" (action req)
        (if Yojson.Safe.equal wire again then "reads back"
         else "CHANGED " ^ Yojson.Safe.to_string again)
        (if back = reply then "reads back" else "CHANGED"))
    cases;
  Printf.printf "a failure reply raises its kind: %s\n"
    (match
       decode_reply Ping
         (`Assoc
            [
              ("ok", `Bool false);
              ("code", `String "paused");
              ("error", `String "x");
            ])
     with
      | () -> "no"
      | exception Tsync_core.Fail.E f -> Tsync_core.Fail.kind_name f.kind);
  Printf.printf "an unknown action is refused: %s\n"
    (match decode (`Assoc [("action", `String "fly")]) with
      | _ -> "no"
      | exception Tsync_core.Fail.E f -> f.reason)
