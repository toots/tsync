open Tsync_status.Status_report
module Uplink = Tsync_store.Uplink

let mib n = n * 1024 * 1024

let usage ?(stacks = Some (mib 2)) ?(swapped = 0) ?anonymous ~cpu ~private_
    ~heap () : usage =
  {
    cpu_seconds = 12.;
    cpu_percent = cpu;
    cpu_percent_avg = cpu;
    rss_bytes = private_;
    private_bytes = private_;
    swapped_bytes = swapped;
    anonymous_bytes = Some (Option.value anonymous ~default:private_);
    file_backed_bytes = Some (mib 9);
    heap_bytes = heap;
    top_heap_bytes = heap;
    stacks_bytes = stacks;
    minor_collections = 10;
    major_collections = 1;
  }

let self ?traffic ?listener ?(recent = []) ?(uplinks = []) ?stacks ?swapped
    ?anonymous ~role ~pid ~uptime ~serves () : self =
  {
    server =
      {
        hostname = "example";
        pid;
        started_at = 0.;
        uptime;
        load_avg = (if role = "supervisor" then Some 0.42 else None);
        role;
        serves;
      };
    usage =
      usage ?stacks ?swapped ?anonymous ~cpu:1.24 ~private_:(mib 61)
        ~heap:(mib 18) ();
    uplinks;
    traffic;
    recent_errors = recent;
    listener;
    pools =
      (if role <> "owner" then []
       else
         [
           { name = "downloads"; in_flight = 8; waiting = 3; max = 8 };
           { name = "forwards"; in_flight = 1; waiting = 0; max = 4 };
         ]);
  }

let settings : settings =
  {
    versioning = true;
    symlinks = `Keep;
    chunk_size = mib 8;
    chunk_size_default = true;
    cache_chunk_size = mib 16;
    max_uploads = 4;
    max_chunk_buffers = 4;
    max_downloads = 8;
    read_only = true;
    project_lease = 30.;
    project_quarantine = 300.;
    project_settle = 600.;
    max_entry_commands = 256;
    batch_delay = 10.;
    project_width = 8;
    projector = None;
    extensions = ["totp"];
    vault_lock = None;
    domain_wide = [("extensions", "main")];
  }

let idle_sync =
  {
    position = Some 1444;
    pending = 0;
    in_flight = None;
    tree_head = Some 1444;
    cannot_follow = None;
    failing = None;
  }

let no_queues =
  {
    pending_files = 0;
    parked = 0;
    in_flight = [];
    bytes_owed = 0;
    last_error = None;
    stalled = None;
  }

let fuse : frontend =
  {
    kind = "fuse";
    pid = Some 101;
    mount = Some "/home/u/tsync/Media";
    port = None;
    open_handles = Some 0;
    bytes_read = Some 0;
    bytes_written = Some 0;
    shared = false;
    read_only = None;
    shares = None;
    unanswered = false;
    unpresented = None;
    untaken = None;
    pending_folders = None;
  }

(* Presented by the store server, merged into the owner's section. *)
let proxy : presented =
  {
    domain = "Media";
    frontend =
      {
        fuse with
        kind = "http-proxy";
        pid = Some 102;
        mount = None;
        port = Some 5446;
        open_handles = None;
        bytes_read = Some 3145728;
        bytes_written = Some 1024;
        shared = true;
        read_only = Some false;
        shares = Some true;
      };
  }

let gcs : backend =
  {
    name = "gcs";
    kind = "gcs";
    role = "main";
    link = Some "wan";
    config = [("bucket", "media-bucket"); ("credentials", "***")];
    reach = Reachable { latency_ms = 51.2 };
    corrupted = Not_checked "no verification has run";
    health = Up;
    disk = None;
    copies =
      Some
        {
          owed = 0;
          parked = 0;
          set_aside = [];
          stalled = None;
          rate = 0.;
          current = None;
        };
    traffic =
      Some { up_bytes = 0; up_rate = 0.; down_bytes = 92; down_rate = 4. };
    totals = None;
  }

let wan : Uplink.link_status =
  {
    name = "wan";
    state = `Steady;
    limit = Measured;
    max_rate = None;
    rate = 2936012.8;
    capacity = Some 3670016.;
    achieved = 2831155.2;
    base_delay_ms = Some 31.;
    queueing_delay_ms = 2.4;
    in_flight = 0;
    window = 0.;
    drops = 0;
    headroom = 0.8;
    target_delay_ms = 50.;
    waiting = 0;
    mode = `Owner;
    own_rate = Some 65536.;
    lessees =
      [
        {
          pid = 101;
          rate = 2936012.8;
          in_flight = 0;
          waiting = 0;
          held_back = false;
          probe_ms = Some 31.;
        };
      ];
  }

let healthy : machine =
  {
    host = "example";
    domains =
      with_presented
        [
          Answered
            {
              name = "Media";
              paused = false;
              main_offline = false;
              settings;
              sync = idle_sync;
              cache =
                {
                  chunks = 7494;
                  bytes = 10630044876;
                  pinned_bytes = 0;
                  max_cache = Some 10737418240;
                };
              set_aside = [];
              queues = no_queues;
              frontends = [fuse];
              backends = [gcs];
            };
        ]
        [proxy; { proxy with domain = "Elsewhere" }];
    processes =
      [
        {
          role = "supervisor";
          pid = Some 100;
          serves = [];
          error = None;
          self =
            Some (self ~role:"supervisor" ~pid:100 ~uptime:671. ~serves:[] ());
        };
        {
          role = "store-server";
          pid = Some 102;
          serves = ["Media"];
          error = None;
          self =
            Some
              (self ~role:"store-server" ~pid:102 ~uptime:669. ~serves:["Media"]
                 ~listener:
                   {
                     port = Some 5446;
                     tls = true;
                     in_flight = 3;
                     data_in_flight = 1;
                     shares_in_flight = 2;
                     shares_max = 64;
                     bytes_read = 3145728;
                     bytes_written = 1024;
                     requests = [("get", 12); ("head", 0); ("put", 2)];
                   }
                 ());
        };
        {
          role = "owner";
          pid = Some 101;
          serves = ["Media"];
          error = None;
          self =
            Some
              (self ~role:"owner" ~pid:101 ~uptime:670. ~serves:["Media"]
                 ~uplinks:
                   [
                     {
                       wan with
                       mode = `Leased;
                       state = `Leased;
                       rate = 2936012.8;
                       in_flight = 8389632;
                       waiting = 1;
                       own_rate = None;
                       lessees = [];
                     };
                   ]
                 ~traffic:
                   {
                     up_bytes = 0;
                     up_rate = 0.;
                     down_bytes = 1946;
                     down_rate = 9.;
                   }
                 ());
        };
      ];
    uplinks = [wan];
    jobs = [];
    warnings = [];
  }

let degraded : machine =
  {
    host = "example";
    domains =
      [
        Answered
          {
            name = "Files";
            paused = true;
            main_offline = true;
            settings =
              {
                settings with
                project_settle = 420.;
                max_entry_commands = 1024;
                batch_delay = 2.;
                projector = Some "71bdd2de2d1c3b5398a19fcd7456a58b";
                domain_wide =
                  [
                    ("projectLease", "default");
                    ("projectQuarantine", "default");
                    ("projectSettle", "main");
                    ("maxEntryCommands", "config");
                    ("vaultLock", "main");
                  ];
                vault_lock =
                  Some
                    {
                      idle_minutes = Some 10;
                      on_screen_lock = true;
                      max_hours = None;
                    };
                symlinks = `Follow;
                chunk_size = mib 4;
                chunk_size_default = false;
                max_uploads = 1;
                max_chunk_buffers = 1;
                max_downloads = 1;
                read_only = false;
              };
            sync =
              {
                position = Some 1440;
                pending = 5;
                in_flight = Some 1441;
                tree_head = Some 1438;
                cannot_follow =
                  Some { entry = 1441; reason = "it is of version 2" };
                failing = Some "s3: this store cannot claim a name [refused]";
              };
            set_aside =
              [
                {
                  file = "Notes/plan.txt";
                  path =
                    "/home/u/.cache/tsync/Files/staged/manifests/Notes/.tsync-bad-plan.txt";
                };
              ];
            cache =
              {
                chunks = 1088;
                bytes = 10200547328;
                pinned_bytes = 331769446;
                max_cache = Some 214748364800;
              };
            queues =
              {
                pending_files = 3;
                parked = 1;
                in_flight = ["Photos/a.jpg"; "Photos/b.jpg"];
                bytes_owed = mib 50;
                last_error = Some "DEADLINE: store did not answer";
                stalled = None;
              };
            frontends =
              [
                {
                  fuse with
                  kind = "http-proxy";
                  pid = None;
                  mount = None;
                  port = Some 5446;
                  unanswered = true;
                };
                {
                  fuse with
                  kind = "cloud_files";
                  mount = Some "C:\\Users\\me\\tsync\\photos";
                  unpresented = Some 2;
                  untaken = Some 1;
                  pending_folders = Some 0;
                };
              ];
            backends =
              [
                {
                  gcs with
                  config = [("bucket", "files")];
                  reach = Unreachable "DNS lookup failed";
                  corrupted = Checked { chunks = 3; truncated = true };
                  copies =
                    Some
                      {
                        owed = 1204;
                        parked = 2;
                        set_aside =
                          [
                            "/home/u/.local/share/tsync/deferred-pending/Files/gcs/00000000000000000042-00000007-311.bad";
                          ];
                        stalled = Some 75.;
                        rate = 0.;
                        current =
                          Some
                            {
                              job =
                                "tsync/Files/manifests/d62e6a4d741d649c/8efbae2a";
                              path =
                                Some
                                  "Music Production/Sabertooth \
                                   Swing/Assets/Sunday Swing June 14 \
                                   2026/2026-06-14 \
                                   Sabertooth/media/SABR_260614_B01/XDROOT/Clip/ALLWAYS0010.MXF";
                              size = Some 5153960755;
                              chunks = 615;
                              checked = 205;
                              sent = 1719664640;
                              elapsed = 3600.;
                              eta = Some 7200.;
                            };
                      };
                  health =
                    Down
                      {
                        held_for = 42.;
                        failures = 5;
                        reason = "connection refused";
                      };
                  traffic = None;
                };
                {
                  gcs with
                  name = "disk";
                  kind = "local";
                  role = "replica";
                  link = None;
                  config = [("path", "/srv/tsync")];
                  reach = Reachable { latency_ms = 0.4 };
                  corrupted = Checked { chunks = 0; truncated = false };
                  disk =
                    Some
                      {
                        free_bytes = 1099511627776;
                        total_bytes = 10995116277760;
                      };
                  traffic = None;
                };
              ];
          };
        Unanswered "Media";
      ];
    processes =
      [
        {
          role = "supervisor";
          pid = Some 100;
          serves = [];
          error = None;
          self =
            Some
              (self ~stacks:None ~swapped:(mib 3) ~anonymous:(mib 50)
                 ~role:"supervisor" ~pid:100 ~uptime:90061. ~serves:[] ());
        };
        {
          role = "owner";
          pid = Some 102;
          serves = ["Media"];
          error = Some "connection refused";
          self =
            Some (self ~role:"owner" ~pid:102 ~uptime:600. ~serves:["Media"] ());
        };
      ];
    uplinks = [];
    jobs =
      [
        {
          pid = 300;
          kind = "import";
          domain = Some "Files";
          state = `Running;
          error = None;
          progress =
            Some
              {
                total = 5000;
                skipped = 0;
                finished = 1200;
                handled = 1200;
                remaining = 3800;
                eta = Some 600.;
              };
          step = Some "importing 1201 of 5000 files: Photos/2026/p.jpg";
        };
      ];
    warnings =
      [
        {
          level = Warn;
          message = "copy replica: parked";
          count = 3;
          first = 900.;
          last = 990.;
          pids = [101];
        };
        {
          level = Err;
          message = "log entry 1441 cannot be followed";
          count = 1;
          first = 500.;
          last = 500.;
          pids = [101];
        };
      ];
  }

let retrying : machine =
  let queues =
    {
      no_queues with
      parked = 1;
      last_error = Some "LOCAL: Media/notes.txt: Permission denied";
      stalled = Some 75.;
    }
  in
  {
    healthy with
    domains =
      List.map
        (function Answered d -> Answered { d with queues } | other -> other)
        healthy.domains;
  }

(* 07 §5.5: each state of a store's totals, one store per state. *)
let counted : machine =
  let none =
    {
      exact = false;
      refreshing = false;
      chunks = None;
      bytes = None;
      manifests = None;
      sampled_ago = None;
      error = None;
    }
  in
  let sample =
    {
      none with
      chunks = Some 12800;
      bytes = Some 53687091200;
      manifests = Some 1;
      sampled_ago = Some 90.;
    }
  in
  let backends =
    List.map
      (fun (name, totals) -> { gcs with name; totals = Some totals })
      [
        ("counting", { none with refreshing = true });
        ("estimate", sample);
        ("exact", { sample with exact = true });
        ("refreshing", { sample with refreshing = true });
        ("failed", { none with error = Some "access denied" });
        ("stale", { sample with error = Some "access denied" });
      ]
  in
  {
    healthy with
    domains =
      List.map
        (function Answered d -> Answered { d with backends } | other -> other)
        healthy.domains;
  }

let () =
  List.iter
    (fun (name, m) ->
      Printf.printf "== %s\n%s\n" name
        (Tsync_status.Status_text.render ~now:1000. m);
      Printf.printf "survives the wire: %b\n\n"
        (machine_of_yojson
           (Yojson.Safe.from_string
              (Yojson.Safe.to_string (machine_to_yojson m)))
        = Ok m))
    [
      ("healthy", healthy);
      ("degraded", degraded);
      ("retrying", retrying);
      ("counted", counted);
    ]
