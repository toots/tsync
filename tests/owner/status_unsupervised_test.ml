(* 07 §5.5 step 3, through the CLI given as argv 1: with no supervisor,
   [tsync status] asks the owners itself. One process owns both domains here,
   and is one row; its jobs and warnings are in the report. *)

open Tsync_core
open Tsync_config
open Tsync_ipc
module Protocol = Tsync_protocol.Protocol

let p fmt = Printf.printf (fmt ^^ "\n%!")
let root = Printf.sprintf "/tmp/tsync-unsup-%d" (Unix.getpid ())
let file name = Filename.concat root name

let () =
  Fs.rm_rf root;
  List.iter
    (fun (var, dir) ->
      Fs.mkdir_p ~perm:0o700 (file dir);
      Unix.putenv var (file dir))
    [("HOME", "home"); ("XDG_DATA_HOME", "data"); ("XDG_CACHE_HOME", "cache")];
  let domain name =
    Printf.sprintf
      {|{"name":"%s","symlinks":"keep","versioning":true,"extensions":[],"frontends":[],
   "backends":[{"type":"local","name":"main","role":"main","path":"%s/%s"}]}|}
      name root name
  in
  Unix.putenv "TSYNC_CONFIG_JSON"
    (Printf.sprintf {|{"name":"test","domains":[%s,%s]}|} (domain "a")
       (domain "b"))

let asked = Atomic.make []

let answer req =
  let name = Option.value ~default:"" (Ipc.field req "domain") in
  match Protocol.decode req with
    | Request (Stats args as r) ->
        if name = "a" then Atomic.set asked (args :: Atomic.get asked);
        Ipc.Reply
          (Protocol.encode_reply r
             {
               domains = [Unanswered name];
               presented = [];
               jobs =
                 (if name = "b" then
                    [
                      {
                        pid = Pid.self ();
                        kind = "import";
                        domain = Some name;
                        state = `Running;
                        error = None;
                        progress = None;
                        step = Some "copying";
                      };
                    ]
                  else []);
               self =
                 Tsync_status.Self_report.self ~role:"owner" ~serves:[name] ();
             })
    | _ -> Ipc.Reply (Ipc.failure (Fail.make Fail.Invalid "only stats"))

let tsync args =
  let out = file "out" in
  let fd = Unix.openfile out [O_WRONLY; O_CREAT; O_TRUNC; O_CLOEXEC] 0o600 in
  let pid =
    Unix.create_process Sys.argv.(1)
      (Array.of_list ("tsync" :: args))
      Unix.stdin fd fd
  in
  Unix.close fd;
  match Unix.waitpid [] pid with
    | _, WEXITED code -> (code, Fs.read_file out)
    | _ -> failwith "tsync was killed"

let () =
  Log.warn "the link is slow";
  Rt.run_sync (fun () ->
      let sockets =
        List.sort_uniq compare
          (List.map (fun d -> Paths.owner_socket (Domain_name.v d)) ["a"; "b"])
      in
      let servers = List.map (fun path -> Ipc.serve ~path answer) sockets in
      let status args =
        Atomic.set asked [];
        let code, out = tsync ("status" :: args) in
        p "$ tsync status %s: exit %d, asked %s" (String.concat " " args) code
          (String.concat "; " (List.map (String.concat ",") (Atomic.get asked)));
        out
      in
      let out = status ["--json"] in
      (match
         Tsync_status.Status_report.machine_of_yojson
           (Yojson.Safe.from_string out)
       with
        | Error e -> p "unreadable report: %s" e
        | Ok m ->
            List.iter
              (fun (x : Tsync_status.Status_report.process) ->
                p "process %s serves %s" x.role (String.concat "," x.serves))
              m.processes;
            List.iter
              (fun (j : Tsync_status.Status_report.job) ->
                p "job %s on %s: %s" j.kind
                  (Option.value ~default:"-" j.domain)
                  (Option.value ~default:"-" j.step))
              m.jobs;
            List.iter
              (fun (w : Tsync_status.Status_report.warning) ->
                p "warning %s, %d time" w.message w.count)
              m.warnings);
      ignore (status ["--json"; "--totals"]);
      ignore (status ["--json"; "--exact"; "--reload"]);
      p "%s" (String.trim (status ["--reload"]));
      List.iter Ipc.close servers);
  Fs.rm_rf root
