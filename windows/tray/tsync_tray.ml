(* The Windows tray (cloud-files §15): Tray_core over a notification-area icon.
   [start] runs the interface thread in C, [set_menu] hands it a snapshot it
   draws without waiting on anything, and [next] returns what the user did.

   A left click toggles tsync-panel (windows-panel.md), a child process served
   over its standard input and output; a right click opens the menu. *)

open Cmdliner
open Tsync_core
open Tsync_menu
open Tsync_tray_core
module M = Menu_model

(** One menu row as C reads it: [id] is the key of a submenu row, else what a
    click on it reports; [checked] is -1 without a checkmark. *)
type row = {
  label : string;
  id : int;
  separator : bool;
  enabled : bool;
  checked : int;
  children : row array;
}
[@@warning "-69"]

external single : unit -> bool = "tsync_wtray_single"
external start : unit -> unit = "tsync_wtray_start"
external next : unit -> int * int = "tsync_wtray_next"
external set_menu : row array -> unit = "tsync_wtray_set_menu"
external set_icon : int -> string -> unit = "tsync_wtray_set_icon"
external notify : string -> string -> unit = "tsync_wtray_notify"
external copy : string -> bool = "tsync_wtray_copy"
external show : string -> bool -> unit = "tsync_wtray_show"
external ask : string -> string -> string option = "tsync_wtray_ask"

let stats_key = 1
let codes_key = 2
let passwords_key = 3

(* ponytail: ids cycle through a fixed table, so a click on a menu left open
   for thousands of rows' worth of refreshes runs a newer row's action. *)
let id_count = 30000

type t = {
  lock : Mutex.t;
  mutable entries : M.entry list;
  mutable stats : M.entry list;
  mutable codes : M.entry list;
  mutable passwords : M.entry list;
  actions : M.action array;
  mutable next_id : int;
  mutable menu : M.t option;
  mutable panel : out_channel option;
}

let tray =
  {
    lock = Mutex.create ();
    entries = [];
    stats = M.stats_placeholder;
    codes = M.codes_placeholder;
    passwords = M.passwords_placeholder;
    actions = Array.make id_count M.Nothing;
    next_id = 0;
    menu = None;
    panel = None;
  }

(* A Win32 menu reads [&] as the mnemonic marker. *)
let label (item : M.item) =
  String.make (4 * item.indent) ' '
  ^ String.concat "&&" (String.split_on_char '&' item.label)

let separator =
  {
    label = "";
    id = 0;
    separator = true;
    enabled = false;
    checked = -1;
    children = [||];
  }

let rec rows entries = Array.of_list (List.map row entries)

and row = function
  | M.Separator -> separator
  | Item item ->
      let children, id =
        match item.action with
          | Show_stats when item.submenu -> (rows tray.stats, stats_key)
          | Show_codes when item.submenu -> (rows tray.codes, codes_key)
          | Show_passwords when item.submenu ->
              (rows tray.passwords, passwords_key)
          | _ when item.children <> [] -> (rows item.children, 0)
          | action ->
              let id = tray.next_id in
              tray.actions.(id) <- action;
              tray.next_id <- (id + 1) mod id_count;
              ([||], id)
      in
      {
        label = label item;
        id;
        separator = false;
        enabled = item.enabled;
        checked =
          (match item.checked with None -> -1 | Some c -> Bool.to_int c);
        children;
      }

let redraw () = Mutex.protect tray.lock (fun () -> set_menu (rows tray.entries))

(* The order of the icon resources, ids 101 + 2 * state. *)
let icon_state : M.state -> int = function
  | `Idle -> 0
  | `Sync -> 1
  | `Paused -> 2
  | `Error -> 3

let platform =
  {
    Tray_core.menu =
      (fun (menu : M.t) ->
        Mutex.protect tray.lock (fun () ->
            tray.entries <- menu.entries;
            tray.menu <- Some menu);
        redraw ();
        set_icon (icon_state menu.icon) menu.tooltip);
    children =
      (fun action entries ->
        Mutex.protect tray.lock (fun () ->
            match action with
              | Show_stats -> tray.stats <- entries
              | Show_codes -> tray.codes <- entries
              | Show_passwords -> tray.passwords <- entries
              | _ -> ());
        redraw ());
    marks = None;
    notify;
    copy =
      (fun code ->
        if copy code then Ok () else Error "the clipboard did not take it");
    show = (fun ~folder path -> show path folder);
    ask_secret = (fun ~title prompt -> ask title prompt);
    can_ask = (fun () -> Ok ());
    code_domains = Fun.id;
  }

(* windows-panel §1: one answer per request line, carrying its [id]. *)
let answer core fields =
  let error why = [("error", `String why)] in
  match fields with
    | _ when List.mem_assoc "state" fields ->
        let menu = Mutex.protect tray.lock (fun () -> tray.menu) in
        [("reply", Tray_core.view_state core menu)]
    | _ -> (
        match (List.assoc_opt "ask" fields, List.assoc_opt "run" fields) with
          | Some (`Assoc ask), _ -> (
              match
                (List.assoc_opt "domain" ask, List.assoc_opt "request" ask)
              with
                | Some (`String domain), Some request -> (
                    match Tray_core.view_ask core domain request with
                      | Ok send ->
                          [("reply", Option.value ~default:`Null (send ()))]
                      | Error `Denied ->
                          error
                            ("only "
                            ^ String.concat ", " Tray_core.view_requests
                            ^ " are relayed")
                      | Error `Invalid -> error "a request is a JSON object")
                | _ -> error "ask needs a domain and a request")
          | None, Some action -> (
              match Tray_core.view_run core action with
                | Ok outcome -> [("reply", `String outcome)]
                | Error () -> error "not an action")
          | _ -> error "a line is state, ask or run")

let writing = Mutex.create ()

let send oc json =
  Mutex.protect writing (fun () ->
      output_string oc (Yojson.Safe.to_string json);
      output_char oc '\n';
      flush oc)

(* ponytail: one fiber per request, which the popup bounds by asking at most
   a few at a time. *)
let rec serve core ic oc =
  match input_line ic with
    | exception (End_of_file | Sys_error _) -> ()
    | line ->
        (match Yojson.Safe.from_string line with
          | `Assoc fields ->
              let id =
                Option.value ~default:`Null (List.assoc_opt "id" fields)
              in
              Rt.spawn ~name:"panel request" (fun () ->
                  try send oc (`Assoc (("id", id) :: answer core fields))
                  with Sys_error _ -> ())
          | _ | (exception Yojson.Json_error _) ->
              Log.warn "tray: the popup wrote a line that is not a JSON object");
        serve core ic oc

let panel_program () =
  Filename.concat (Filename.dirname Sys.executable_name) "tsync-panel.exe"

let start_panel core =
  let program = panel_program () in
  let child_in, to_child = Unix.pipe ~cloexec:true ()
  and from_child, child_out = Unix.pipe ~cloexec:true () in
  let pid =
    Unix.create_process program [| program |] child_in child_out Unix.stderr
  in
  Unix.close child_in;
  Unix.close child_out;
  let oc = Unix.out_channel_of_descr to_child
  and ic = Unix.in_channel_of_descr from_child in
  set_binary_mode_out oc true;
  set_binary_mode_in ic true;
  Rt.spawn ~name:"panel" (fun () ->
      serve core ic oc;
      Mutex.protect tray.lock (fun () -> tray.panel <- None);
      close_in_noerr ic;
      close_out_noerr oc;
      ignore (Unix.waitpid [] pid));
  oc

(* windows-panel §1: started at the first click, kept, and started again
   after it exits. *)
let toggle_panel core =
  match Mutex.protect tray.lock (fun () -> tray.panel) with
    | Some oc -> (
        try send oc (`Assoc [("toggle", `Bool true)]) with Sys_error _ -> ())
    | None when not (Sys.file_exists (panel_program ())) ->
        notify "tsync"
          "The panel is not installed; right-click the icon for the menu."
    | None -> (
        match start_panel core with
          | oc ->
              Mutex.protect tray.lock (fun () -> tray.panel <- Some oc);
              send oc (`Assoc [("toggle", `Bool true)])
          | exception Unix.Unix_error (e, _, _) ->
              Log.warn "tray: tsync-panel did not start: %s"
                (Unix.error_message e))

let rec events core =
  match next () with
    | 0, _ ->
        Tray_core.opened core;
        events core
    | 3, _ ->
        toggle_panel core;
        events core
    | 1, id ->
        let action = Mutex.protect tray.lock (fun () -> tray.actions.(id)) in
        Rt.spawn ~name:"tray action" (fun () ->
            Tray_core.run_action core action);
        events core
    | _ -> ignore (Rt.Promise.try_resolve (Tray_core.finished core) 0)

let run () =
  if not (single ()) then 0
  else (
    Log.debug "tray: starting";
    let core = Tray_core.create ~quit:"Quit tsync tray" platform in
    start ();
    Rt.spawn ~name:"tray events" (fun () -> events core);
    Rt.spawn ~name:"tray poll" (fun () -> Tray_core.poll core);
    Rt.Promise.await (Tray_core.finished core))

(* A windowed program's warnings go to tray.log beside the service log. *)
let log_to_file () =
  match Tsync_config.Paths.service_log () with
    | Some service_log when not (Unix.isatty Unix.stderr) ->
        let file = Filename.concat (Filename.dirname service_log) "tray.log" in
        Fs.mkdir_p ~durable:false (Filename.dirname file);
        let fd = Fs.unix_openfile file [O_WRONLY; O_APPEND; O_CREAT] 0o644 in
        Fs.with_fd fd (fun fd -> Unix.dup2 ~cloexec:false fd Unix.stderr)
    | _ -> ()

let main verbose =
  Fs.attach_missing_handles ();
  log_to_file ();
  Atomic.set Log.min_level (if verbose then Log.Debug else Log.Warn);
  Atomic.set Log.sink Log.stderr_sink;
  Rt.run_sync run

let verbose = Arg.(value & flag & info ["v"; "verbose"] ~doc:"Log debug lines.")

let () =
  let info =
    Cmd.info "tsync-tray" ~version:"%%VERSION%%"
      ~doc:"Show the state of tsync's domains in the notification area."
  in
  match Cmd.eval_value (Cmd.v info Term.(const main $ verbose)) with
    | Ok (`Ok code) -> exit code
    | Ok (`Help | `Version) -> exit 0
    | Error _ -> exit 1
