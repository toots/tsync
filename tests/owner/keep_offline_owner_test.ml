(* Keeping offline through the owner (08 §3.4): restore with keep "forever",
   the row it leaves, and evict refused under a kept folder. *)

open Tsync_core
open Tsync_ipc
open Tsync_owner

let p fmt = Printf.printf (fmt ^^ "\n%!")

(* Short: on macOS the owner's socket lives under the home directory, and a
   Unix socket path holds about 100 bytes. *)
let root = Printf.sprintf "/tmp/tsync-keep-%d" (Unix.getpid ())
let home = Filename.concat root "home"

let () =
  List.iter
    (fun d -> Fs.mkdir_p ~perm:0o700 (Filename.concat root d))
    ["home"; "data"; "cache"];
  Unix.putenv "HOME" home;
  Unix.putenv "XDG_DATA_HOME" (Filename.concat root "data");
  Unix.putenv "XDG_CACHE_HOME" (Filename.concat root "cache")

let socket = Filename.concat root "data/tsync/test.sock"

let config =
  Tsync_config.Config.of_string
    (Printf.sprintf
       {|{"name":"test","domains":[
  {"name":"docs","symlinks":"keep","versioning":true,"extensions":[],"frontends":["http-proxy"],
   "backends":[{"type":"local","name":"main","role":"main","path":"%s/store"}]}]}|}
       root)

let ask fields =
  Ipc.call socket
    (`Assoc
       (("domain", `String "docs")
       :: List.map (fun (k, v) -> (k, `String v)) fields))

let field r k =
  match r with
    | `Assoc l -> Option.value ~default:`Null (List.assoc_opt k l)
    | _ -> `Null

let show label r =
  let keys = ["ok"; "error"; "restored"; "evicted"; "failed"] in
  p "%-28s %s" label
    (Yojson.Safe.to_string
       (`Assoc
          (List.filter_map
             (fun k -> match field r k with `Null -> None | v -> Some (k, v))
             keys)))

let show_row label rel =
  let r = ask [("action", "stat"); ("rel", rel)] in
  let item = match field r "item" with `Null -> r | i -> i in
  p "%-28s availability=%s pinnedUntil=%b" label
    (match field item "availability" with `String s -> s | _ -> "none")
    (field item "pinnedUntil" <> `Null)

let write parent name body =
  let staging = Filename.concat home name in
  Fs.write_file_for_test staging body;
  ignore
    (ask
       [
         ("action", "write");
         ("parentRef", parent);
         ("name", name);
         ("staging", staging);
       ])

let rec wait_serving n =
  match Ipc.call socket (`Assoc [("action", `String "ping")]) with
    | _ -> ()
    | exception _ when n > 0 ->
        Rt.sleep 0.05;
        wait_serving (n - 1)

let () =
  Owner.stop_on_signals ();
  Rt.run_sync (fun () ->
      let owner =
        Rt.async (fun () ->
            Owner.run ~socket config config.Tsync_config.Config.domains)
      in
      wait_serving 100;
      let notes =
        match
          field
            (ask
               [("action", "mkdir"); ("parentRef", "root"); ("name", "notes")])
            "item"
        with
          | `Assoc _ as i -> (
              match field i "ref" with `String r -> r | _ -> assert false)
          | _ -> assert false
      in
      write notes "a.txt" "alpha";
      write notes "b.txt" "beta";
      write "root" "other.txt" "other";
      ignore (ask [("action", "sync")]);
      p "== restore forever";
      show "restore notes forever"
        (ask [("action", "restore"); ("rel", "notes"); ("keep", "forever")]);
      show_row "notes/a.txt" "notes/a.txt";
      show_row "other.txt" "other.txt";
      p "== evict under a kept folder";
      show "evict notes/a.txt"
        (ask [("action", "evict"); ("rel", "notes/a.txt")]);
      show_row "notes/a.txt" "notes/a.txt";
      p "== evict the kept folder";
      show "evict notes" (ask [("action", "evict"); ("rel", "notes")]);
      show_row "notes/a.txt" "notes/a.txt";
      show "evict notes/a.txt again"
        (ask [("action", "evict"); ("rel", "notes/a.txt")]);
      ignore (ask [("action", "stop")]);
      p "exit status %d" (Rt.Promise.await owner));
  Fs.rm_rf root
