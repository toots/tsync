open Cmdliner
open Tsync_core
open Tsync_ipc
open Tsync_config
open Cli
module R = Tsync_status.Status_report

let answer args socket domain =
  match
    Tsync_protocol.Protocol.call ?domain socket (Stats ("frontend" :: args))
  with
    | a -> Ok a
    | exception e -> Error (Fail.classify e).reason

let process ~role ~serves = function
  | Ok (a : R.answer) ->
      {
        R.role;
        pid = Some a.self.server.pid;
        serves;
        error = None;
        self = Some a.self;
      }
  | Error e -> { R.role; pid = None; serves; error = Some e; self = None }

(* A process that serves several domains answers once for each. *)
let one_per_pid processes =
  List.fold_left
    (fun kept (p : R.process) ->
      let same (k : R.process) = p.pid <> None && k.pid = p.pid in
      if List.exists same kept then
        List.map
          (fun (k : R.process) ->
            if same k then { k with serves = k.serves @ p.serves } else k)
          kept
      else kept @ [p])
    [] processes

(* 07 §5.5 step 3: with no supervisor, every owner and the store server
   answer for themselves. *)
let fold_owners args config : R.machine =
  let domains = match config with Some c -> c.Config.domains | None -> [] in
  let owners =
    Rt.map_concurrently
      (fun (d : Config.domain) ->
        let name = Domain_name.to_string d.name in
        (name, answer args (Paths.owner_socket d.name) (Some name)))
      domains
  in
  let server = answer args (Paths.store_server_socket ()) None in
  let processes =
    one_per_pid
      (List.map (fun (name, a) -> process ~role:"owner" ~serves:[name] a) owners
      @
        match server with
        | Ok _ -> [process ~role:"store-server" ~serves:[] server]
        | Error _ -> [])
  in
  {
    host = Unix.gethostname ();
    domains =
      R.with_presented (R.answered owners)
        (match server with Ok x -> x.presented | Error _ -> []);
    processes;
    uplinks = [];
    jobs =
      List.concat_map
        (fun (_, a) ->
          match a with Ok (a : R.answer) -> a.jobs | Error _ -> [])
        owners;
    warnings = R.warnings_of processes;
  }

let report args config =
  match
    Ipc.call
      (Paths.supervisor_socket ())
      (`Assoc
         [
           ("action", `String "stats"); ("arg", `String (String.concat "," args));
         ])
  with
    | reply -> (
        match R.machine_of_yojson reply with
          | Ok m -> m
          | Error e -> fail "the supervisor's report is unreadable: %s" e)
    | exception Ipc.Not_serving _ -> fold_owners args config

(* 07 §5.5: targets are resolved once, so a [-w] redraw does not re-read the
   config. *)
let status json totals exact reload watch verbose =
  set_verbose verbose;
  let args =
    (if totals || exact then ["totals"] else [])
    @ if exact then ["exact"] else []
  in
  run (fun () ->
      if reload && args = [] then
        fail "--reload recounts what --totals reports; pass --totals too";
      let config = config_opt () in
      let print ?(args = args) () =
        let m = report args config in
        if json then
          print_endline
            (Yojson.Safe.pretty_to_string
               (match R.machine_to_yojson m with
                 | `Assoc l -> `Assoc (("t", `Float (Unix.gettimeofday ())) :: l)
                 | j -> j))
        else
          print_string
            (Tsync_status.Status_text.render ~now:(Unix.gettimeofday ()) m)
      in
      let first = if reload then args @ ["reload"] else args in
      match watch with
        | Some period when not json ->
            let rec loop first =
              print_string "\027[H\027[2J";
              print ~args:first ();
              flush stdout;
              Rt.sleep period;
              loop args
            in
            loop first
        | _ ->
            print ~args:first ();
            0)

let status_cmd =
  let json = Arg.(value & flag & info ["json"] ~doc:"Print the report as JSON.")
  and totals =
    Arg.(
      value & flag
      & info ["totals"]
          ~doc:
            "Also report how many chunks, bytes and manifests each store \
             holds. They are counted in the background: the first report says \
             so, and a later one has the result.")
  and exact =
    Arg.(
      value & flag
      & info ["exact"]
          ~doc:
            "Count every chunk rather than estimate from a sample; implies \
             $(b,--totals).")
  and reload =
    Arg.(value & flag & info ["reload"] ~doc:"With $(b,--totals), count again.")
  and watch =
    Arg.(
      value
      & opt (some float) None
      & info ["w"; "watch"] ~docv:"S" ~doc:"Redraw every $(docv) seconds.")
  in
  cmd "status" ~doc:"Report what tsync is doing."
    Term.(const status $ json $ totals $ exact $ reload $ watch $ verbose)

let cmds = [status_cmd]
