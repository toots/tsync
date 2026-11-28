(* setup-link §5.3: the owner's [setup_link] refuses a domain it serves and one
   reached through no tsync server, with §5.1's sentences. *)

open Tsync_core
open Tsync_ipc
open Tsync_owner

let p fmt = Printf.printf (fmt ^^ "\n%!")

let root =
  Filename.concat
    (Filename.get_temp_dir_name ())
    (Printf.sprintf "tsync-setup-link-%d" (Unix.getpid ()))

(* A short directory: a Unix socket path holds about 100 bytes. *)
let sock_dir = Printf.sprintf "/tmp/tsync-sl-%d" (Unix.getpid ())
let socket = Filename.concat sock_dir "s.sock"

let () =
  List.iter
    (fun d -> Fs.mkdir_p ~perm:0o700 (Filename.concat root d))
    ["home"; "data"; "cache"];
  Fs.mkdir_p ~perm:0o700 sock_dir;
  Unix.putenv "HOME" (Filename.concat root "home");
  Unix.putenv "XDG_DATA_HOME" (Filename.concat root "data");
  Unix.putenv "XDG_CACHE_HOME" (Filename.concat root "cache")

let json_path p = Yojson.Safe.to_string (`String p)

let config =
  Tsync_config.Config.of_string
    (Printf.sprintf
       {|{"name":"test","domains":[
  {"name":"served","symlinks":"keep","versioning":true,"frontends":["http-proxy"],
   "backends":[{"type":"local","name":"main","role":"main","path":%s}]},
  {"name":"local","symlinks":"keep","versioning":true,"frontends":["android"],
   "backends":[{"type":"local","name":"main","role":"main","path":%s}]}]}|}
       (json_path (root ^ "/store"))
       (json_path (root ^ "/store2")))

let call fields =
  Ipc.call socket (`Assoc (List.map (fun (k, v) -> (k, `String v)) fields))

let rec wait_serving n =
  match call [("action", "ping")] with
    | _ -> ()
    | exception _ when n > 0 ->
        Rt.sleep 0.05;
        wait_serving (n - 1)

let ask domain =
  let reply = call [("action", "setup_link"); ("domain", domain)] in
  let field k = Option.value ~default:"-" (Ipc.field reply k) in
  p "%s: code %s, url %s, error %s" domain (field "code")
    (if Ipc.field reply "url" = None then "none" else "given")
    (field "error")

(* No frontend is started: the requests need none. *)
let present _ _ ~publish:_ = (Handler.no_hooks, ignore)

let () =
  Owner.stop_on_signals ();
  Rt.run_sync (fun () ->
      let owner =
        Rt.async (fun () ->
            Owner.run ~present ~shared:true ~roots:[] ~socket config
              config.domains)
      in
      wait_serving 100;
      ask "served";
      ask "local";
      ignore (call [("action", "stop")]);
      p "exit status %d" (Rt.Promise.await owner));
  ignore
    (Sys.command
       (Printf.sprintf "rm -rf %s %s" (Filename.quote root)
          (Filename.quote sock_dir)))
