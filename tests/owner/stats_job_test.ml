(* 07 §5.5: an owner's [stats] names the job it runs now, and no job once it
   ended. The report is asked for from inside the job's own output stream. *)

open Tsync_core
open Tsync_ipc
open Tsync_owner
module Protocol = Tsync_protocol.Protocol

let p fmt = Printf.printf (fmt ^^ "\n%!")
let root = Printf.sprintf "/tmp/tsync-statsjob-%d" (Unix.getpid ())

let () =
  Fs.rm_rf root;
  List.iter
    (fun (var, dir) ->
      let dir = Filename.concat root dir in
      Fs.mkdir_p ~perm:0o700 dir;
      Unix.putenv var dir)
    [("HOME", "home"); ("XDG_DATA_HOME", "data"); ("XDG_CACHE_HOME", "cache")]

let config =
  Tsync_config.Config.of_string
    (Printf.sprintf
       {|{"name":"test","domains":[
  {"name":"d","symlinks":"keep","versioning":true,"extensions":[],"frontends":["http-proxy"],
   "backends":[{"type":"local","name":"main","role":"main","path":"%s/store"}]}]}|}
       root)

let jobs handler =
  match (Handler.call handler (Stats [])).jobs with
    | [] -> "none"
    | jobs ->
        String.concat "; "
          (List.map
             (fun (j : Tsync_status.Status_report.job) ->
               Printf.sprintf "%s on %s, %s" j.kind
                 (Option.value ~default:"-" j.domain)
                 (if j.state = `Running then "running" else "ended"))
             jobs)

let () =
  Rt.run_sync (fun () ->
      Owner.one_shot ~what:"test" config (List.hd config.domains)
        (fun handler ->
          p "before: %s" (jobs handler);
          let dry_run =
            Jobs.Gc
              {
                apply = false;
                verify = false;
                abort = false;
                budget = None;
                expire = None;
              }
          in
          let during = Atomic.make None in
          (match
             Handler.answer handler
               (Protocol.encode (Job { job = dry_run; narrate = false }))
           with
            | Ipc.Stream run ->
                ignore
                  (run (fun _ ->
                       if Atomic.get during = None then
                         Atomic.set during (Some (jobs handler))))
            | _ -> p "a job is not streamed");
          p "during: %s" (Option.value ~default:"no line" (Atomic.get during));
          p "after:  %s" (jobs handler)));
  Fs.rm_rf root
