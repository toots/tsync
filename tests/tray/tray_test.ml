(* The tray as a process on a private session bus, with a scripted host and a
   popup double (linux-tray.md §9). Scenarios run side by side, each on its
   own bus; a scenario's lines are printed together, in a fixed order. *)
open Tsync_core
open Tsync_dbus
open Tsync_tray_lib

let tray_exe = Filename.concat (Sys.getcwd ()) Sys.argv.(1)
let owner_double = Filename.concat (Sys.getcwd ()) Sys.argv.(2)
let root = Printf.sprintf "/tmp/tt-%d" (Unix.getpid ())
let poll_interval = 3.

(* How long anything that must happen is waited for. Nothing is timed against
   it: order is read from what the doubles recorded (linux-tray.md §9). *)
let patience = 30.

let write file text =
  Fs.mkdir_p ~perm:0o700 (Filename.dirname file);
  let temporary = file ^ ".new" in
  let oc = open_out_gen [Open_wronly; Open_creat; Open_trunc] 0o600 temporary in
  output_string oc text;
  close_out oc;
  Unix.rename temporary file

let read file = Option.value ~default:"" (Fs.read_file_opt file)
let lines file = List.filter (( <> ) "") (String.split_on_char '\n' (read file))

let rec wait_until ?(timeout = patience) condition =
  condition ()
  || timeout > 0.
     &&
     (Rt.sleep 0.05;
      wait_until ~timeout:(timeout -. 0.05) condition)

let children = ref []
let children_lock = Mutex.create ()

let spawn ?(env = Unix.environment ()) ?(out = Unix.stdout) ?(err = Unix.stderr)
    program arguments =
  let pid =
    Unix.create_process_env program
      (Array.of_list (program :: arguments))
      env Unix.stdin out err
  in
  Mutex.protect children_lock (fun () -> children := pid :: !children);
  pid

type signal = { at : float; member : string }

(* One scenario's bus, directories, host connection and what the host saw. *)
type world = {
  dir : string;
  address : string;
  daemon : int;
  host : Bus.t;
  lock : Mutex.t;
  mutable signals : signal list;
  mutable registrations : string list;
  mutable file_manager : (string * string) list;
  mutable file_manager_answers : bool;
  mutable notifications : string list;
  mutable tray : int;
  out : Buffer.t;
}

let say w fmt =
  Printf.ksprintf (fun s -> Buffer.add_string w.out (s ^ "\n")) fmt

let check w title ok = say w "%s: %s" title (if ok then "yes" else "NO")
let locked w f = Mutex.protect w.lock f
let path w = Filename.concat w.dir
let item w = Printf.sprintf "org.kde.StatusNotifierItem-%d-1" w.tray
let watcher = "org.kde.StatusNotifierWatcher"
let file_manager = "org.freedesktop.FileManager1"

let host_handler w message =
  let reply values = Bus.send w.host (Dbus.method_return message values) in
  match (Dbus.kind message, Dbus.interface message, Dbus.member message) with
    | Signal, _, member ->
        locked w (fun () ->
            w.signals <- { at = Rt.now (); member } :: w.signals)
    | Method_call, _, "RegisterStatusNotifierItem" ->
        (match Dbus.body message with
          | [String name] ->
              locked w (fun () -> w.registrations <- name :: w.registrations)
          | _ -> ());
        reply []
    | Method_call, "org.freedesktop.DBus.Properties", "Get" ->
        reply [Variant (Bool true)]
    | Method_call, _, (("ShowFolders" | "ShowItems") as member) ->
        (match Dbus.body message with
          | [Array (_, [String uri]); String _] ->
              locked w (fun () ->
                  w.file_manager <- (member, uri) :: w.file_manager)
          | _ -> ());
        if locked w (fun () -> w.file_manager_answers) then reply []
    | Method_call, _, "Notify" ->
        (match Dbus.body message with
          | [_; _; _; String summary; String body; _; _; _] ->
              locked w (fun () ->
                  w.notifications <- (summary ^ ": " ^ body) :: w.notifications)
          | _ -> ());
        reply [Uint32 1]
    | Method_call, _, _ ->
        Bus.send w.host
          (Dbus.error_reply message
             ~name:"org.freedesktop.DBus.Error.UnknownMethod" "no")
    | _ -> ()

let bus_call ?(connection : Bus.t option) w member arguments =
  Bus.call
    (Option.value ~default:w.host connection)
    ~timeout:5. ~destination:"org.freedesktop.DBus"
    ~path:"/org/freedesktop/DBus" ~interface:"org.freedesktop.DBus" ~member
    arguments

let own ?connection w name =
  ignore (bus_call ?connection w "RequestName" [String name; Uint32 4])

let has_owner w name = bus_call w "NameHasOwner" [String name] = Ok [Bool true]
let counter = ref 0
let counter_lock = Mutex.create ()

let world () =
  let n =
    Mutex.protect counter_lock (fun () ->
        incr counter;
        !counter)
  in
  let dir = Printf.sprintf "%s/%d" root n in
  List.iter
    (fun d -> Fs.mkdir_p ~perm:0o700 (Filename.concat dir d))
    ["h"; "c/tsync"; "d/tsync"; "bin"; "rt"];
  (* The bus has no service directory: the system's session configuration
     would start the real file manager for a call to its name. *)
  write
    (Filename.concat dir "bus.conf")
    (Printf.sprintf
       {|<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN" "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>session</type>
  <listen>unix:path=%s</listen>
  <policy context="default">
    <allow send_destination="*" eavesdrop="true"/>
    <allow eavesdrop="true"/>
    <allow own="*"/>
  </policy>
</busconfig>
|}
       (Filename.concat dir "rt/bus"));
  let read_end, write_end = Unix.pipe ~cloexec:false () in
  let daemon =
    spawn ~out:write_end "dbus-daemon"
      [
        "--config-file=" ^ Filename.concat dir "bus.conf";
        "--nofork";
        "--print-address=1";
      ]
  in
  Unix.close write_end;
  let ic = Unix.in_channel_of_descr read_end in
  let address = input_line ic in
  close_in ic;
  write
    (Filename.concat dir "bin/xdg-open")
    (Printf.sprintf
       "#!/bin/sh\necho \"$(date +%%s.%%N) $1\" >> %s/xdg-open.log\n" dir);
  Unix.chmod (Filename.concat dir "bin/xdg-open") 0o700;
  write
    (Filename.concat dir "bin/panel")
    (Printf.sprintf "#!/bin/sh\necho \"$*\" >> %s/panel.log\n" dir);
  Unix.chmod (Filename.concat dir "bin/panel") 0o700;
  let w =
    {
      dir;
      address;
      daemon;
      host = Bus.connect address;
      lock = Mutex.create ();
      signals = [];
      registrations = [];
      file_manager = [];
      file_manager_answers = true;
      notifications = [];
      tray = 0;
      out = Buffer.create 1024;
    }
  in
  Rt.spawn ~name:"host" (fun () -> Bus.serve w.host (host_handler w));
  ignore (bus_call w "AddMatch" [String "type='signal'"]);
  w

(* [bare] leaves only the scenario's own helpers on the PATH: this machine's
   wl-copy and kdialog are never the ones a scenario means. *)
let environment ?(address = true) ?(runtime = false) ?(wayland = false)
    ?(bare = false) w =
  let dropped =
    [
      "HOME=";
      "XDG_";
      "DBUS_SESSION_BUS_ADDRESS=";
      "TSYNC_CONFIG_JSON=";
      "PATH=";
      "WAYLAND_DISPLAY=";
      "TSYNC_PANEL=";
    ]
  in
  Array.of_list
    ([
       "HOME=" ^ path w "h";
       "XDG_CONFIG_HOME=" ^ path w "c";
       "XDG_DATA_HOME=" ^ path w "d";
       "TSYNC_PANEL=" ^ path w "bin/panel";
       ("PATH=" ^ path w "bin" ^ if bare then "" else ":" ^ Sys.getenv "PATH");
     ]
    @ (if wayland then ["WAYLAND_DISPLAY=wayland-test"] else [])
    @ (if address then ["DBUS_SESSION_BUS_ADDRESS=" ^ w.address] else [])
    @ (if runtime then ["XDG_RUNTIME_DIR=" ^ path w "rt"] else [])
    @ List.filter
        (fun v ->
          not (List.exists (fun prefix -> String.starts_with ~prefix v) dropped))
        (Array.to_list (Unix.environment ())))

let run_tray ?address ?runtime ?wayland ?bare ?(arguments = []) w =
  let file name =
    Unix.openfile (path w name) [O_WRONLY; O_CREAT; O_APPEND] 0o600
  in
  let out = file "tray.out" and err = file "tray.err" in
  let pid =
    spawn
      ~env:(environment ?address ?runtime ?wayland ?bare w)
      ~out ~err tray_exe arguments
  in
  Unix.close out;
  Unix.close err;
  pid

let start_tray ?wayland ?bare w =
  w.tray <- run_tray ?wayland ?bare w;
  if not (wait_until (fun () -> has_owner w (item w))) then
    failwith "the tray did not start"

let exit_status ?(timeout = patience) pid =
  let status = ref None in
  ignore
    (wait_until ~timeout (fun () ->
         match Unix.waitpid [WNOHANG] pid with
           | 0, _ -> false
           | _, WEXITED code ->
               status := Some code;
               true
           | _ -> true));
  !status

let socket w name = path w (Printf.sprintf "d/tsync/tsync-%s.sock" name)
let script w name action = path w (Printf.sprintf "o-%s/%s" name action)

let configure w names =
  write
    (path w "c/tsync/config.json")
    (Printf.sprintf {|{"name":"test","domains":[%s]}|}
       (String.concat ","
          (List.map
             (fun name ->
               Printf.sprintf
                 {|{"name":%S,"symlinks":"keep","versioning":true,
                    "frontends":[{"type":"fuse","mountPoint":"/cfg/%s"}],
                    "backends":[{"type":"local","name":"main","role":"main","path":"/srv/%s"}]}|}
                 name name name)
             names)))

let owner ?(mode = "scripted") ?(status = {|{"ok":true}|}) w name =
  Fs.mkdir_p ~perm:0o700 (path w ("o-" ^ name));
  write (script w name "status") status;
  let null = Unix.openfile Filename.null [O_WRONLY] 0 in
  ignore
    (spawn ~out:null owner_double [mode; socket w name; path w ("o-" ^ name)]);
  Unix.close null;
  if not (wait_until (fun () -> Sys.file_exists (socket w name))) then
    failwith "an owner double did not start"

let requests w name action =
  List.length
    (List.filter
       (fun line ->
         Text.contains line (Printf.sprintf {|"action":"%s"|} action))
       (lines (script w name "requests")))

(* What an owner double recorded of one request: when it arrived and when its
   client hung up. *)
type exchange = { action : string; arrived : float; hung_up : float option }

let exchanges w name action =
  let table = Hashtbl.create 16 and order = ref [] in
  List.iter
    (fun line ->
      match String.split_on_char ' ' line with
        | [time; connection; "request"; action] ->
            Hashtbl.replace table connection
              { action; arrived = float_of_string time; hung_up = None };
            order := connection :: !order
        | [time; connection; "close"] ->
            Option.iter
              (fun e ->
                Hashtbl.replace table connection
                  { e with hung_up = Some (float_of_string time) })
              (Hashtbl.find_opt table connection)
        | _ -> ())
    (lines (script w name "events"));
  List.filter
    (fun e -> e.action = action)
    (List.rev_map (Hashtbl.find table) !order)

(* The helper's log: when it ran, and on what. *)
let helper_runs w =
  List.filter_map
    (fun line ->
      match String.index_opt line ' ' with
        | Some i ->
            Some
              ( float_of_string (String.sub line 0 i),
                String.sub line (i + 1) (String.length line - i - 1) )
        | None -> None)
    (lines (path w "xdg-open.log"))

let call_at w ~path:object_path ~interface member arguments =
  Bus.call w.host ~timeout:patience ~destination:(item w) ~path:object_path
    ~interface ~member arguments

let tray_call w member arguments =
  call_at w ~path:"/Tray" ~interface:"org.tsync.Tray" member arguments

let field name = function `Assoc l -> List.assoc_opt name l | _ -> None

let state w =
  match tray_call w "State" [] with
    | Ok [String s] -> ( try Yojson.Safe.from_string s with _ -> `Null)
    | _ -> `Null

let entries w =
  match Option.bind (field "menu" (state w)) (field "entries") with
    | Some (`List l) -> l
    | _ -> []

let label e = match field "label" e with Some (`String s) -> s | _ -> "---"
let labels w = List.map label (entries w)

let find w prefix =
  List.find_opt (fun e -> String.starts_with ~prefix (label e)) (entries w)

let shows w prefix = wait_until (fun () -> find w prefix <> None)

(* A view's call: the text answered, or the error's name. *)
let text_of = function
  | Ok [Dbus.String s] -> Ok s
  | Ok _ -> Error "not a string"
  | Error e -> Error e

let run w action =
  text_of (tray_call w "Run" [String (Yojson.Safe.to_string action)])

let ask w domain request =
  text_of
    (tray_call w "Ask" [String domain; String (Yojson.Safe.to_string request)])

(* For an action whose reply waits on what the test does next. *)
let run_async w action = Rt.spawn ~name:"run" (fun () -> ignore (run w action))
let action name = `Assoc [("action", `String name)]

let signals ?(since = 0.) w member =
  List.rev
    (List.filter
       (fun s -> s.member = member && s.at >= since)
       (locked w (fun () -> w.signals)))

let shown w = locked w (fun () -> List.rev w.file_manager)

let outcome = function
  | Ok _ -> "answered"
  | Error name -> (
      match String.rindex_opt name '.' with
        | Some i -> String.sub name (i + 1) (String.length name - i - 1)
        | None -> name)

let busy name size =
  Printf.sprintf
    {|{"ok":true,"pendingUploads":1,"uploading":[{"name":"%s","rel":"d/%s","size":%d}]}|}
    name name size

(* Helper doubles run under a bare PATH (see environment), so they name every
   command they use by its absolute path. *)
let helper_double w name body =
  let file = path w ("bin/" ^ name) in
  write file ("#!/bin/sh\n" ^ body);
  Unix.chmod file 0o700

(* Records its arguments, one call per line, and what it was given. *)
let wl_copy_double w =
  helper_double w "wl-copy"
    (Printf.sprintf
       "echo \"$*\" >> %s/wl-copy.args\n/bin/cat >> %s/wl-copy.in\n" w.dir w.dir)

(* Answers each call with the next line of kdialog.answers: CANCEL exits 1, a
   line WAIT first waits for the file go. *)
let kdialog_double w =
  helper_double w "kdialog"
    (Printf.sprintf
       {|echo "$*" >> %s/kdialog.args
answer=$(/usr/bin/head -n 1 %s/kdialog.answers)
/usr/bin/sed -i 1d %s/kdialog.answers
if [ "$answer" = WAIT ]; then
  while [ ! -e %s/go ]; do /usr/bin/sleep 0.05; done
  answer=$(/usr/bin/head -n 1 %s/kdialog.answers)
  /usr/bin/sed -i 1d %s/kdialog.answers
fi
[ "$answer" = CANCEL ] && exit 1
echo "$answer"
|}
       w.dir w.dir w.dir w.dir w.dir w.dir)

(* §9 "Every call is answered". *)
let calls w =
  configure w ["photos"];
  owner w "photos";
  start_tray w;
  ignore (shows w "photos — Up to date");
  let item_path = "/StatusNotifierItem"
  and properties = "org.freedesktop.DBus.Properties" in
  let show title result = say w "%-52s %s" title (outcome result) in
  List.iter
    (fun interface ->
      show (interface ^ " GetAll")
        (call_at w ~path:item_path ~interface:properties "GetAll"
           [String interface]);
      show
        (interface ^ " Get IconName")
        (call_at w ~path:item_path ~interface:properties "Get"
           [String interface; String "IconName"]);
      List.iter
        (fun (member, arguments) ->
          show
            (interface ^ " " ^ member)
            (call_at w ~path:item_path ~interface member arguments))
        [
          ("Activate", [Dbus.Int32 0; Int32 0]);
          ("SecondaryActivate", [Int32 0; Int32 0]);
          ("ContextMenu", [Int32 0; Int32 0]);
          ("Activate", [String "wrong"]);
          ("Scroll", [Int32 1; String "vertical"]);
          ("Nope", []);
        ])
    ["org.kde.StatusNotifierItem"; "org.freedesktop.StatusNotifierItem"];
  show "item Get, unknown property"
    (call_at w ~path:item_path ~interface:properties "Get"
       [String "org.kde.StatusNotifierItem"; String "Nope"]);
  show "item Get, another interface"
    (call_at w ~path:item_path ~interface:properties "Get"
       [String "org.example.Other"; String "Id"]);
  show "item GetAll, another interface"
    (call_at w ~path:item_path ~interface:properties "GetAll"
       [String "org.example.Other"]);
  show "item Set"
    (call_at w ~path:item_path ~interface:properties "Set"
       [String "org.kde.StatusNotifierItem"; String "Id"; Variant (String "x")]);
  show "item Introspect"
    (call_at w ~path:item_path ~interface:"org.freedesktop.DBus.Introspectable"
       "Introspect" []);
  show "item Peer.Ping"
    (call_at w ~path:item_path ~interface:"org.freedesktop.DBus.Peer" "Ping" []);
  show "item Peer.GetMachineId"
    (call_at w ~path:item_path ~interface:"org.freedesktop.DBus.Peer"
       "GetMachineId" []);
  show "item, a known member on an unknown interface"
    (call_at w ~path:item_path ~interface:"org.example.Other" "Activate"
       [Int32 0; Int32 0]);
  show "item, no interface header, Activate"
    (call_at w ~path:item_path ~interface:"" "Activate" [Int32 0; Int32 0]);
  show "item, no interface header, GetAll"
    (call_at w ~path:item_path ~interface:"" "GetAll"
       [String "org.kde.StatusNotifierItem"]);
  show "item, no interface header, unknown member"
    (call_at w ~path:item_path ~interface:"" "Nope" []);
  show "an unknown path"
    (call_at w ~path:"/Elsewhere" ~interface:"org.kde.StatusNotifierItem"
       "Activate" [Int32 0; Int32 0]);
  show "the old menu path"
    (call_at w ~path:"/MenuBar" ~interface:"com.canonical.dbusmenu" "GetLayout"
       [Int32 0; Int32 (-1); Array ("s", [])]);
  List.iter
    (fun (title, member, arguments) ->
      show ("tray " ^ title) (tray_call w member arguments))
    [
      ("State", "State", []);
      ("State, an argument", "State", [Dbus.String "x"]);
      ("Ask status", "Ask", [String "photos"; String {|{"action":"status"}|}]);
      ("Ask, no domain", "Ask", [String {|{"action":"status"}|}]);
      ("Ask, not JSON", "Ask", [String "photos"; String "{nope"]);
      ("Ask, no action", "Ask", [String "photos"; String "{}"]);
      ( "Ask passwords_get",
        "Ask",
        [String "photos"; String {|{"action":"passwords_get","id":"x"}|}] );
      ("Run nothing", "Run", [String "{}"]);
      ("Run, not JSON", "Run", [String "{nope"]);
      ("Run, an unknown action", "Run", [String {|{"launch":true}|}]);
      ("Run, an integer", "Run", [Int32 1]);
      ("Nope", "Nope", []);
    ];
  show "tray GetAll"
    (call_at w ~path:"/Tray" ~interface:properties "GetAll"
       [String "org.tsync.Tray"]);
  show "tray Introspect"
    (call_at w ~path:"/Tray" ~interface:"org.freedesktop.DBus.Introspectable"
       "Introspect" []);
  match
    call_at w ~path:item_path ~interface:properties "GetAll"
      [String "org.kde.StatusNotifierItem"]
  with
    | Ok [Array (_, entries)] ->
        let names =
          List.filter_map
            (function Dbus.Dict_entry (String k, _) -> Some k | _ -> None)
            entries
        in
        say w "ItemIsMenu: %s; a Menu property: %b"
          (match
             List.find_map
               (function
                 | Dbus.Dict_entry (String "ItemIsMenu", Variant (Bool b)) ->
                     Some (string_of_bool b)
                 | _ -> None)
               entries
           with
            | Some b -> b
            | None -> "absent")
          (List.mem "Menu" names)
    | _ -> say w "item GetAll: ?"

(* §9 "The bus is served while owners are silent": a reply reaches the host
   while the tray's request to the silent party is still outstanding. *)
let served w =
  configure w ["quiet"; "busy"];
  owner ~mode:"silent" w "quiet";
  owner w "busy";
  write (script w "busy" "pause") "silent";
  locked w (fun () -> w.file_manager_answers <- false);
  own w file_manager;
  start_tray w;
  ignore (shows w "busy — Up to date");
  let probe () =
    ignore (state w);
    ignore
      (call_at w ~path:"/StatusNotifierItem"
         ~interface:"org.freedesktop.DBus.Properties" "GetAll"
         [String "org.kde.StatusNotifierItem"]);
    Unix.gettimeofday ()
  in
  let during action trigger =
    let before = List.length (exchanges w "quiet" action) in
    trigger ();
    let arrived () = List.length (exchanges w "quiet" action) > before in
    if not (wait_until arrived) then say w "during %s: NO REQUEST" action
    else (
      let answered = probe () in
      let abandoned () =
        (List.nth (exchanges w "quiet" action) before).hung_up
      in
      ignore (wait_until (fun () -> abandoned () <> None));
      say w
        "State and GetAll answered while the %s request to the silent owner is \
         outstanding: %s"
        action
        (match abandoned () with
          | Some hung_up when answered < hung_up -> "yes"
          | Some _ -> "NO, only after the tray gave up on the owner"
          | None -> "NO, the request was never abandoned"))
  in
  during "status" ignore;
  let relayed = ref (Error "no reply") in
  during "stats" (fun () ->
      Rt.spawn ~name:"ask" (fun () ->
          relayed := ask w "quiet" (`Assoc [("action", `String "stats")])));
  check w "a relayed request to the silent owner answers no reply"
    (wait_until (fun () -> !relayed = Ok ""));
  during "pause" (fun () -> run_async w (`Assoc [("setPaused", `Bool true)]));
  run_async w (`Assoc [("openFolder", `String "busy")]);
  ignore (wait_until (fun () -> shown w <> []));
  let answered = probe () in
  ignore (wait_until (fun () -> helper_runs w <> []));
  say w "and while the call to a silent file manager is outstanding: %s"
    (match helper_runs w with
      | (ran, _) :: _ when answered < ran -> "yes"
      | _ :: _ -> "NO, only after the fallback ran"
      | [] -> "NO, the fallback never ran");
  say w "the silent owner's row: %s"
    (match find w "quiet" with Some e -> label e | None -> "none");
  check w "the hold switch reached the other owner"
    (wait_until (fun () -> requests w "busy" "pause" = 1))

(* §9 "One silent owner costs one deadline": every owner is asked before the
   tray gives up on any. *)
let asked_before_any_abandoned w action names silent =
  let first name =
    match exchanges w name action with e :: _ -> Some e | [] -> None
  in
  let settled () =
    List.for_all (fun n -> first n <> None) names
    && List.for_all
         (fun n -> Option.bind (first n) (fun e -> e.hung_up) <> None)
         silent
  in
  wait_until settled
  &&
  let latest_arrival =
    List.fold_left
      (fun t n -> Float.max t (Option.get (first n)).arrived)
      0. names
  and first_abandon =
    List.fold_left
      (fun t n -> Float.min t (Option.get (Option.get (first n)).hung_up))
      infinity silent
  in
  latest_arrival < first_abandon

let deadline ~silent count w =
  let names = List.init count (Printf.sprintf "d%02d") in
  configure w names;
  List.iteri
    (fun i name ->
      if i < silent then owner ~mode:"silent" w name
      else owner w name ~status:(busy "f.bin" 10))
    names;
  start_tray w;
  let current () =
    let labels = labels w in
    List.length (List.filter (String.ends_with ~suffix:"Not answering") labels)
    = silent
    && List.length (List.filter (String.ends_with ~suffix:"— Syncing") labels)
       = count - silent
  in
  say w "%d domains, %d silent: every row current: %s" count silent
    (if wait_until current then "yes" else "NO");
  check w "every owner asked before the tray gave up on any"
    (asked_before_any_abandoned w "status" names
       (List.filteri (fun i _ -> i < silent) names))

(* §9 "Signals only on change". *)
let quiet_signals w =
  configure w ["photos"];
  owner w "photos" ~status:(busy "a.bin" 1);
  start_tray w;
  ignore (shows w "photos — Syncing");
  let settled = Rt.now () in
  Rt.sleep ((2. *. poll_interval) +. 0.5);
  say w "two refreshes with the same status: %d NewIcon, %d NewToolTip"
    (List.length (signals ~since:settled w "NewIcon"))
    (List.length (signals ~since:settled w "NewToolTip"));
  let changed = Rt.now () in
  write (script w "photos" "status") {|{"ok":true}|};
  check w "a changed status signals NewIcon and NewToolTip"
    (wait_until (fun () ->
         signals ~since:changed w "NewIcon" <> []
         && signals ~since:changed w "NewToolTip" <> []))

(* §8: a click opens the popup, or toggles the one running. *)
let popup w =
  configure w ["photos"];
  owner w "photos";
  start_tray w;
  let spawned () = lines (path w "panel.log") in
  ignore
    (call_at w ~path:"/StatusNotifierItem"
       ~interface:"org.kde.StatusNotifierItem" "Activate" [Int32 12; Int32 34]);
  check w "with no popup running a click starts one"
    (wait_until (fun () -> spawned () <> []));
  say w "it was given: %s" (String.concat " | " (spawned ()));
  let toggles = ref [] and toggles_lock = Mutex.create () in
  let fake = Bus.connect w.address in
  Rt.spawn ~name:"popup double" (fun () ->
      Bus.serve fake (fun message ->
          match (Dbus.kind message, Dbus.member message, Dbus.body message) with
            | Method_call, "Toggle", [Int32 x; Int32 y] ->
                Mutex.protect toggles_lock (fun () ->
                    toggles := (Dbus.path message, x, y) :: !toggles);
                Bus.send fake (Dbus.method_return message [])
            | Method_call, _, _ ->
                Bus.send fake
                  (Dbus.error_reply message
                     ~name:"org.freedesktop.DBus.Error.UnknownMethod" "no")
            | _ -> ()));
  own ~connection:fake w "org.tsync.Panel";
  ignore
    (call_at w ~path:"/StatusNotifierItem"
       ~interface:"org.kde.StatusNotifierItem" "ContextMenu" [Int32 5; Int32 6]);
  check w "with a popup running a click toggles it"
    (wait_until (fun () ->
         Mutex.protect toggles_lock (fun () -> !toggles) = [("/Panel", 5, 6)]));
  (* A start would follow the toggle's failure, not its success: a moment is
     enough to see none. *)
  Rt.sleep 0.5;
  say w "and starts nothing: %d starts" (List.length (spawned ()))

(* §8: what the popup may ask, and copies made by the tray. *)
let view w =
  configure w ["work"];
  owner w "work" ~status:{|{"ok":true,"extensions":["vault","passwords"]}|};
  write
    (script w "work" "passwords_list")
    {|{"ok":true,"records":[{"id":"51c0","kind":"login","title":"GitHub","username":"me"}]}|};
  write
    (script w "work" "passwords_get")
    {|{"ok":true,"id":"51c0","password":"hunter2"}|};
  wl_copy_double w;
  own w "org.freedesktop.Notifications";
  start_tray ~wayland:true ~bare:true w;
  ignore (shows w "work");
  say w "State lists the domains: %s"
    (match field "domains" (state w) with
      | Some j -> Yojson.Safe.to_string j
      | None -> "?");
  let relayed reply =
    match reply with Ok s -> Text.contains s {|"ok":true|} | _ -> false
  in
  check w "Ask relays status" (relayed (ask w "work" (action "status")));
  check w "Ask relays passwords_list, which carries no password"
    (match ask w "work" (action "passwords_list") with
      | Ok s -> Text.contains s "GitHub" && not (Text.contains s "hunter2")
      | Error _ -> false);
  say w "Ask passwords_get: %s"
    (outcome
       (ask w "work"
          (`Assoc [("action", `String "passwords_get"); ("id", `String "51c0")])));
  check w "and the owner never saw it" (requests w "work" "passwords_get" = 0);
  say w "Ask, a domain that is not configured: %s"
    (match ask w "elsewhere" (action "status") with
      | Ok "" -> "no reply"
      | Ok s -> s
      | Error e -> e);
  let copy domain =
    run w
      (`Assoc
         [
           ( "copyPassword",
             `Assoc [("domain", `String domain); ("id", `String "51c0")] );
         ])
  in
  say w "Run copyPassword answers: %S"
    (match copy "work" with Ok s -> s | Error e -> "error " ^ e);
  check w "the password went to wl-copy on its standard input"
    (lines (path w "wl-copy.in") = ["hunter2"]);
  check w "no argument and no notification holds it"
    (not
       (List.exists
          (fun l -> Text.contains l "hunter2")
          (lines (path w "wl-copy.args") @ locked w (fun () -> w.notifications))));
  say w "Run copyPassword, a domain that is not configured: %S"
    (match copy "elsewhere" with Ok s -> s | Error e -> "error " ^ e)

(* §9 "Hold switch", "Mount point" with a silent owner, "Reveal" with no file
   manager. *)
let hold w =
  configure w ["quiet"; "refusing"; "willing"];
  owner w "refusing"
    ~status:
      {|{"ok":true,"mount":"/reported/refusing","downloading":[{"name":"a b.txt","rel":"sub dir/a b.txt"}]}|};
  write
    (script w "refusing" "pause")
    {|{"ok":false,"code":"internal","error":"the disk is full"}|};
  owner w "willing";
  write (script w "willing" "pause") {|{"ok":true,"paused":true}|};
  owner ~mode:"silent" w "quiet";
  start_tray w;
  ignore (shows w "willing — Up to date");
  run_async w (`Assoc [("setPaused", `Bool true)]);
  check w
    "with one owner silent the others are asked, each before the tray gave up \
     on the silent one"
    (asked_before_any_abandoned w "pause"
       ["refusing"; "willing"; "quiet"]
       ["quiet"]);
  let logged () =
    Text.contains (read (path w "tray.err")) "refusing"
    && Text.contains (read (path w "tray.err")) "the disk is full"
  in
  check w "the refusal is logged with the domain and the reason"
    (wait_until logged);
  let polled = requests w "willing" "status" in
  ignore (wait_until (fun () -> requests w "willing" "status" > polled));
  say w "the switch is what the owners report: %s"
    (match Option.bind (find w "Pause syncing") (field "checked") with
      | Some (`Bool true) -> "checked"
      | Some (`Bool false) | None -> "unchecked"
      | Some _ -> "?");
  let opens () =
    run_async w (`Assoc [("openFolder", `String "refusing")]);
    run_async w (`Assoc [("openFolder", `String "quiet")]);
    run_async w
      (`Assoc
         [
           ( "reveal",
             `Assoc
               [
                 ("domain", `String "refusing");
                 ("rel", `String "sub dir/a b.txt");
               ] );
         ])
  in
  opens ();
  check w "with no file manager the helper is run"
    (wait_until (fun () -> List.length (helper_runs w) = 3));
  List.iter (say w "xdg-open %s")
    (List.sort compare (List.map snd (helper_runs w)));
  own w file_manager;
  opens ();
  ignore (wait_until (fun () -> List.length (shown w) = 3));
  List.iter
    (fun (member, uri) -> say w "%s %s" member uri)
    (List.sort compare (shown w));
  say w "the helper was not run again: %d lines" (List.length (helper_runs w))

let nobody w =
  configure w ["quiet"];
  owner ~mode:"silent" w "quiet";
  start_tray w;
  ignore (shows w "quiet — Not answering");
  say w "icon %s, switch enabled %s"
    (match
       call_at w ~path:"/StatusNotifierItem"
         ~interface:"org.freedesktop.DBus.Properties" "Get"
         [String "org.kde.StatusNotifierItem"; String "IconName"]
     with
      | Ok [Variant (String s)] -> s
      | _ -> "?")
    (match Option.bind (find w "Pause syncing") (field "enabled") with
      | Some (`Bool b) -> string_of_bool b
      | _ -> "?")

(* §9 "Panel lifecycle". *)
let panel w =
  configure w ["photos"];
  owner w "photos";
  start_tray w;
  ignore (shows w "photos — Up to date");
  let warnings () =
    List.length
      (List.filter
         (fun l -> Text.contains l "no StatusNotifier host is running")
         (lines (path w "tray.err")))
  in
  (* The tray looks for a host on a fiber of its own: the watcher appears only
     once it has looked. *)
  ignore (wait_until (fun () -> warnings () > 0));
  say w "started before the watcher: %d registrations"
    (List.length (locked w (fun () -> w.registrations)));
  own w watcher;
  check w "registered when the watcher appears"
    (wait_until (fun () -> locked w (fun () -> w.registrations) = [item w]));
  (* That registration announces the icon and the tooltip too: they are let
     through before the next ones are counted. *)
  ignore
    (wait_until (fun () ->
         List.length (signals w "NewIcon") >= 2
         && List.length (signals w "NewToolTip") >= 2));
  let other = Bus.connect w.address in
  Rt.spawn ~name:"second watcher" (fun () -> Bus.serve other (host_handler w));
  let before = Rt.now () in
  ignore (bus_call w "ReleaseName" [String watcher]);
  own ~connection:other w watcher;
  check w "registered again when the watcher's name changes owner"
    (wait_until (fun () ->
         List.length (locked w (fun () -> w.registrations)) = 2));
  check w "then NewIcon and NewToolTip on both interfaces"
    (wait_until (fun () ->
         List.length (signals ~since:before w "NewIcon") = 2
         && List.length (signals ~since:before w "NewToolTip") = 2));
  Rt.sleep (2. *. poll_interval);
  say w "with no host at start it runs and warns once: %d" (warnings ())

(* §9 "Session", "Quit". *)
let session w =
  configure w ["photos"];
  owner w "photos";
  let pid = run_tray ~address:false w in
  say w "no bus address and no session socket: exit %s"
    (match exit_status pid with Some c -> string_of_int c | None -> "none");
  say w "%s" (String.trim (read (path w "tray.err")));
  say w "no bus was started for it: %b"
    ( bus_call w "ListNames" [] |> function
      | Ok [Array (_, names)] ->
          not
            (List.exists
               (function
                 | Dbus.String n ->
                     String.starts_with ~prefix:"org.kde.StatusNotifierItem" n
                 | _ -> false)
               names)
      | _ -> false );
  w.tray <- run_tray ~address:false ~runtime:true w;
  check w "with the session socket present it uses it"
    (wait_until (fun () -> has_owner w (item w)));
  let second = run_tray w in
  say w "a second tray: exit %s"
    (match exit_status second with Some c -> string_of_int c | None -> "none");
  say w "%s" (String.trim (read (path w "tray.out")));
  say w "items on the bus: %d"
    (match bus_call w "ListNames" [] with
      | Ok [Array (_, names)] ->
          List.length
            (List.filter
               (function
                 | Dbus.String n ->
                     String.starts_with ~prefix:"org.kde.StatusNotifierItem" n
                 | _ -> false)
               names)
      | _ -> -1);
  let bad = run_tray ~arguments:["--nope"] w in
  say w "a command-line error: exit %s"
    (match exit_status bad with Some c -> string_of_int c | None -> "none");
  ignore (shows w "photos — Up to date");
  run_async w (`Assoc [("quit", `Bool true)]);
  say w "after Quit: exit %s"
    (match exit_status w.tray with Some c -> string_of_int c | None -> "none");
  say w "and the owner still answers: %b"
    (Tsync_ipc.Ipc.ask ~deadline:2. (socket w "photos")
       (`Assoc [("action", `String "ping")])
    <> None);
  w.tray <- run_tray w;
  ignore (wait_until (fun () -> has_owner w (item w)));
  Unix.kill w.daemon Sys.sigterm;
  say w "when the bus closes: exit %s"
    (match exit_status w.tray with Some c -> string_of_int c | None -> "none")

(* §9 "Config". *)
let config w =
  owner w "photos";
  owner w "music";
  start_tray w;
  let header () = shows w "tsync — No domains configured" in
  let repaired names =
    configure w names;
    shows w (List.hd names ^ " — Up to date")
  in
  check w "with no config it runs and shows no domains" (header ());
  check w "the domains appear after it is written" (repaired ["photos"]);
  write (path w "c/tsync/config.json") "{not json";
  check w "a config that is not JSON shows no domains" (header ());
  check w "repaired without a restart" (repaired ["photos"]);
  write
    (path w "c/tsync/config.json")
    {|{"domains":[{"name":"photos"}],"bogus":1}|};
  check w "a config that fails validation shows no domains" (header ());
  check w "repaired without a restart" (repaired ["photos"]);
  configure w ["photos"; "music"];
  configure w ["music"];
  ignore
    (wait_until (fun () -> find w "photos" = None && find w "music" <> None));
  say w "rewritten twice in quick succession: %s"
    (String.concat " | "
       (List.filter (fun l -> Text.contains l " — ") (labels w)));
  say w "one warning per distinct reason: %d"
    (List.length
       (List.filter
          (fun l -> Text.contains l "tray: no domains")
          (lines (path w "tray.err"))))

let codes_row w = find w "One-time codes"

(* A dialog's text may span lines; each call starts with its title. *)
let dialogs w =
  List.filter
    (String.starts_with ~prefix:"--title")
    (lines (path w "kdialog.args"))

(* The config lists no extension: the status says which are in force. *)
let with_totp = {|{"ok":true,"extensions":["totp"]}|}

let two_records =
  {|{"ok":true,"records":[{"id":"3f2a","issuer":"ACME Co","account":"john","code":"000000","secondsLeft":9},{"id":"9c1e","issuer":"GitHub","account":"me","code":"000000","secondsLeft":9}],"corrupt":[]}|}

let restart_tray ?wayland ?bare w =
  Unix.kill w.tray Sys.sigterm;
  ignore (exit_status w.tray);
  start_tray ?wayland ?bare w;
  ignore (shows w "work")

let copy_code w domain id =
  run w
    (`Assoc
       [("copyCode", `Assoc [("domain", `String domain); ("id", `String id)])])

(* §9 "Codes". *)
let codes w =
  configure w ["work"; "home"; "plain"];
  owner w "work" ~status:with_totp;
  owner w "home" ~status:with_totp;
  owner w "plain";
  write (script w "work" "totp_list") two_records;
  write
    (script w "home" "totp_list")
    {|{"ok":false,"code":"locked","error":"the vault is locked"}|};
  write
    (script w "work" "totp_code")
    {|{"ok":true,"code":"492039","secondsLeft":12}|};
  write
    (script w "home" "totp_code")
    {|{"ok":false,"code":"locked","error":"the vault is locked"}|};
  wl_copy_double w;
  own w "org.freedesktop.Notifications";
  start_tray ~wayland:true ~bare:true w;
  check w "a code domain on Wayland with wl-copy has the codes row"
    (wait_until (fun () -> codes_row w <> None));
  say w "Ask totp_list of work: %s"
    (match ask w "work" (action "totp_list") with
      | Ok s -> if Text.contains s "ACME Co" then "the records" else s
      | Error e -> e);
  say w "and of the locked home: %s"
    (match ask w "home" (action "totp_list") with
      | Ok s -> if Text.contains s {|"locked"|} then "locked" else s
      | Error e -> e);
  say w "Run copyCode answers: %S"
    (match copy_code w "work" "3f2a" with Ok s -> s | Error e -> "error " ^ e);
  let arguments = lines (path w "wl-copy.args") in
  say w "wl-copy ran with: %s" (String.concat " | " arguments);
  check w "the owner's code is on its standard input"
    (lines (path w "wl-copy.in") = ["492039"]);
  check w "no argument holds the code"
    (not (List.exists (fun a -> Text.contains a "492039") arguments));
  check w "no notification holds the code"
    (not
       (List.exists
          (fun n -> Text.contains n "492039")
          (locked w (fun () -> w.notifications))));
  say w "Run copyCode of the locked home answers: %S"
    (match copy_code w "home" "3f2a" with Ok s -> s | Error e -> "error " ^ e);
  restart_tray ~bare:true w;
  check w "with no WAYLAND_DISPLAY there is no codes row"
    (Rt.sleep (2. *. poll_interval);
     codes_row w = None);
  Sys.remove (path w "bin/wl-copy");
  restart_tray ~wayland:true ~bare:true w;
  check w "with no wl-copy there is no codes row"
    (Rt.sleep (2. *. poll_interval);
     codes_row w = None)

(* §9 "Unlock". *)
let unlock w =
  configure w ["home"];
  owner w "home" ~status:with_totp;
  write
    (script w "home" "vault_status")
    {|{"ok":true,"vault":"locked","enrolled":true}|};
  write
    (script w "home" "vault_unlock")
    {|{"ok":false,"code":"denied","error":"wrong passphrase"}|};
  write (path w "kdialog.answers") "first-guess\nWAIT\nsecond-guess\nCANCEL\n";
  wl_copy_double w;
  kdialog_double w;
  own w "org.freedesktop.Notifications";
  start_tray ~wayland:true ~bare:true w;
  ignore (shows w "home");
  let unlock () = run_async w (`Assoc [("unlock", `String "home")]) in
  unlock ();
  check w "Run unlock sends vault_unlock"
    (wait_until (fun () -> requests w "home" "vault_unlock" = 1));
  check w "a denied unlock asks again"
    (wait_until (fun () -> List.length (dialogs w) = 2));
  write (script w "home" "vault_unlock") {|{"ok":true}|};
  write (path w "go") "";
  check w "the second answer is sent"
    (wait_until (fun () -> requests w "home" "vault_unlock" = 2));
  check w "the second dialog carries the owner's sentence"
    (Text.contains (List.nth (dialogs w) 1) "wrong passphrase");
  let sent = lines (script w "home" "requests") in
  check w "each answer went to the owner, in order"
    (List.exists (fun l -> Text.contains l "first-guess") sent
    && List.exists (fun l -> Text.contains l "second-guess") sent);
  check w "no helper's arguments hold a passphrase"
    (not
       (List.exists
          (fun l -> Text.contains l "guess")
          (lines (path w "kdialog.args"))));
  unlock ();
  check w "a cancelled dialog sends nothing"
    (wait_until (fun () -> List.length (dialogs w) = 3)
    &&
    (Rt.sleep 1.;
     requests w "home" "vault_unlock" = 2));
  Sys.remove (path w "bin/kdialog");
  unlock ();
  check w "with no kdialog, a notification"
    (wait_until (fun () -> locked w (fun () -> w.notifications) <> []));
  say w "it says: %s"
    (String.concat " | " (locked w (fun () -> w.notifications)))

(* The scenarios that measure a bound run first, one at a time: beside a
   dozen trays starting at once they would measure the machine. *)
let measured =
  [
    ("the bus is served while owners are silent", served);
    ("one silent owner of 2", deadline ~silent:1 2);
    ("one silent owner of 20", deadline ~silent:1 20);
    ("20 silent owners of 20", deadline ~silent:20 20);
  ]

let side_by_side =
  [
    ("every call is answered", calls);
    ("signals only on change", quiet_signals);
    ("a click opens the popup", popup);
    ("what the popup may ask; copies", view);
    ("hold switch, mount point, reveal", hold);
    ("nobody answering", nobody);
    ("panel lifecycle", panel);
    ("session and quit", session);
    ("config", config);
    ("one-time codes", codes);
    ("unlock", unlock);
  ]

let () =
  Fs.mkdir_p ~perm:0o700 root;
  let only = if Array.length Sys.argv > 3 then Some Sys.argv.(3) else None in
  let selected =
    List.filter (fun (title, _) ->
        match only with None -> true | Some o -> Text.contains title o)
  in
  let run (title, scenario) =
    let w = world () in
    (try scenario w with e -> say w "FAILED: %s" (Printexc.to_string e));
    (title, Buffer.contents w.out)
  in
  let results =
    Rt.run_sync (fun () ->
        let first = List.map run (selected measured) in
        first
        @ Rt.map_concurrently
            (fun (delay, scenario) ->
              Rt.sleep delay;
              run scenario)
            (List.mapi
               (fun i scenario -> (0.5 *. float_of_int i, scenario))
               (selected side_by_side)))
  in
  List.iter (fun pid -> try Unix.kill pid Sys.sigkill with _ -> ()) !children;
  List.iter
    (fun (title, text) -> Printf.printf "== %s\n%s\n" title text)
    results;
  if results = [] then failwith "no scenario ran";
  Printf.printf "%d scenarios\n" (List.length results);
  if only = None then Test_support.finish root
