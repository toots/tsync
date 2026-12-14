(* server_mem N: what a store server keeps after N puts of 8 MiB bodies, idle,
   then after the housekeeping an owner and a store server run every minute. *)

open Tsync_core
open Tsync_store
open Tsync_http
module P = Tsync_http_proxy.Store_server

let secret = String.make 40 's'
let mib n = float_of_int n /. 1048576.

let show label =
  let u = Usage.sample () in
  Printf.printf "%-34s private %6.1f  anonymous %6.1f  heap %5.1f MiB\n%!" label
    (mib u.private_)
    (mib (Option.value ~default:0 u.anonymous))
    (mib u.heap)

let () =
  let n = int_of_string Sys.argv.(1) in
  let root = Sys.argv.(2) in
  Fs.rm_rf root;
  Rt.run_sync (fun () ->
      let proxy =
        P.create ~max_concurrent:4
          [
            {
              P.name = "d";
              domain = Domain_name.v "d";
              secret;
              read_only = false;
              domain_settings =
                {
                  chunk = 8 * 1024 * 1024;
                  symlinks = `Skip;
                  lease = 20.;
                  quarantine = 200.;
                  settle = 420.;
                  entry_commands = 64;
                  projector = None;
                  extensions = [];
                  vault_lock = Tsync_core.Vault_lock.none;
                };
              store = Local.create ~name:"d" (Filename.concat root "d");
              share = `Off;
              wake = ignore;
            };
          ]
      in
      let server =
        Server.serve
          [Unix.ADDR_INET (Unix.inet_addr_loopback, 0)]
          (fun r read_body -> P.handle proxy r read_body)
      in
      let url =
        match Server.addresses server with
          | [ADDR_INET (_, port)] -> Printf.sprintf "http://127.0.0.1:%d" port
          | _ -> assert false
      in
      let client =
        (Option.get (Driver.find "http-proxy")).create ~admission:Uplink.none
          ~domain:(Domain_name.v "d") ~name:"proxy-d"
          [("url", Field_spec.S url); ("secret", Field_spec.S secret)]
      in
      show "start";
      let body = Bigstring.create (8 * 1024 * 1024) in
      Bigarray.Array1.fill body 'x';
      for i = 1 to n do
        client.put (Key.v (Printf.sprintf "tsync/d/chunks/%04d" i)) body
      done;
      show (Printf.sprintf "after %d puts" n);
      Rt.sleep 5.;
      show "idle 5 s";
      Usage.release_if_fragmented ();
      Usage.release_if_fragmented ();
      show "after two housekeeping passes";
      Option.iter
        (fun s ->
          Printf.printf "pid %d\n%!" (Unix.getpid ());
          Unix.sleepf (float_of_string s))
        (Sys.getenv_opt "MEM_PAUSE"))
