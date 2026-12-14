open Tsync_core
open Tsync_config
open Tsync_owner
open Tsync_ipc
module R = Tsync_status.Status_report

(* Linux numbering: the consumer is the Android host. *)
let enoent = 2
let eio = 5
let ebadf = 9
let eacces = 13
let enospc = 28

let errno_of = function
  | Unix.Unix_error (Unix.ENOSPC, _, _) -> enospc
  | e -> (
      match (Fail.classify e).kind with
        | Absent -> enoent
        | Denied -> eacces
        | _ -> eio)

let sentence = function
  | Config.Invalid reason -> reason
  | e -> (Fail.classify e).reason

(* Notices are hints (android §4.2), so the oldest goes when the host does not
   drain them. *)
module Notices = struct
  let limit = 1024
  let m = Mutex.create ()
  let arrived = Condition.create ()
  let pending : string Queue.t = Queue.create ()

  let push json =
    Mutex.protect m (fun () ->
        if Queue.length pending >= limit then ignore (Queue.pop pending);
        Queue.push (Yojson.Safe.to_string json) pending;
        Condition.signal arrived);
    1

  let next () =
    Mutex.protect m (fun () ->
        while Queue.is_empty pending do
          Condition.wait arrived m
        done;
        Queue.pop pending)
end

let next_notice = Notices.next

type host = { trust_store : string option; transfer_root : string }

let host : host option Atomic.t = Atomic.make None

type bounds = {
  workers : int option;
  may_block : int option;
  release_growth : int option;
}

let init ?bounds ?trust_store ~transfer_root () =
  Option.iter
    (fun b ->
      Rt.configure ?workers:b.workers ?max_blocking:b.may_block ();
      Option.iter Usage.set_release_growth b.release_growth)
    bounds;
  Atomic.set host (Some { trust_store; transfer_root });
  Atomic.set Tsync_http.Transport.cleartext_local_only true

(* android §4.1: the core's traffic does not pass the platform's cleartext
   switch, so the config is checked here too. *)
let refuse_cleartext (dom : Config.domain) =
  List.iter
    (fun (b : Config.backend) ->
      match Config.str b "url" with
        | Some url when String.starts_with ~prefix:"http://" url ->
            let rest = String.sub url 7 (String.length url - 7) in
            let authority = List.hd (String.split_on_char '/' rest) in
            let name =
              if String.starts_with ~prefix:"[" authority then
                List.hd (String.split_on_char ']' authority) ^ "]"
              else List.hd (String.split_on_char ':' authority)
            in
            if
              not
                (Tsync_http.Transport.is_loopback name
                || Field_spec.is_local_network name)
            then
              raise
                (Config.Invalid
                   (Printf.sprintf
                      "backend %s: %s is a cleartext URL to a host off the \
                       local network, which this device refuses; use https://"
                      b.bname url))
        | _ -> ())
    dom.backends

let load ?candidate name =
  let config =
    match
      match candidate with Some _ -> candidate | None -> Paths.read_config ()
    with
      | Some text -> Config.of_user_string text
      | None -> Fail.absent "no config at %s" (Paths.config_file ())
  in
  let dom =
    Config.resolve ?name:(if name = "" then None else Some name) config
  in
  if Config.frontend dom "android" = None then
    Fail.invalid "%s is not configured with the android frontend"
      (Domain_name.to_string dom.name);
  if Atomic.get host <> None then refuse_cleartext dom;
  (config, dom)

let check_config ?candidate name =
  match load ?candidate name with _ -> "" | exception e -> sentence e

let check_trust_store trust_store =
  let certificate = "-----BEGIN CERTIFICATE-----" in
  let holds_one =
    match Fs.read_file_opt trust_store with
      | None -> false
      | Some pem ->
          let n = String.length certificate in
          let rec from i =
            i + n <= String.length pem
            && (String.sub pem i n = certificate || from (i + 1))
          in
          from 0
  in
  if not holds_one then
    Fail.raise_ Fail.Local "the trust store %s holds no certificate" trust_store

type opened = {
  owner : Owner.embedded;
  version : Tsync_sync.Local_ops.handle;
  size : int;
}

let handles : (int, opened) Hashtbl.t = Hashtbl.create 16
let handles_m = Mutex.create ()
let last_handle = ref 0

let frontend () : R.frontend option =
  Some
    {
      kind = "android";
      pid = Some (Pid.self ());
      mount = None;
      port = None;
      open_handles =
        Some (Mutex.protect handles_m (fun () -> Hashtbl.length handles));
      bytes_read = None;
      bytes_written = None;
      shared = false;
      read_only = None;
      shares = None;
      unanswered = false;
      unpresented = None;
      untaken = None;
      pending_folders = None;
    }

(* Replaced whole under [boot_m], so foreign threads read it without a lock. *)
let booted : (string * Owner.embedded) list Atomic.t = Atomic.make []
let boot_m = Mutex.create ()
let booted_owner name = List.assoc_opt name (Atomic.get booted)

let boot_once ?pull_params name =
  let config, dom = load name in
  Option.iter
    (fun tls ->
      match Tsync_http.Transport.tls_impl_of_string tls with
        | Some impl -> Atomic.set Tsync_http.Transport.tls_impl (Some impl)
        | None -> Fail.invalid "unknown TLS implementation %S" tls)
    config.tls;
  let roots =
    match Atomic.get host with
      | Some h ->
          Option.iter check_trust_store h.trust_store;
          [h.transfer_root]
      | None -> [Paths.home ()]
  in
  let key = Domain_name.to_string dom.name in
  if booted_owner key = None then (
    let owner =
      Owner.embed ?pull_params ~role:"app" ~what:"the tsync app" ~roots
        ~publish:Notices.push ~frontend config dom
    in
    Owner.maintain owner;
    Atomic.set booted ((key, owner) :: Atomic.get booted))

(* ponytail: one lock for every domain's boot, since a boot reads no store;
   per-domain locks if one domain's recovery ever holds the others back. *)
let boot ?pull_params name =
  Mutex.protect boot_m (fun () ->
      if booted_owner name <> None then ""
      else (
        match Rt.run_sync (fun () -> boot_once ?pull_params name) with
          | () -> ""
          | exception e -> sentence e))

let reply_in (owner : Owner.embedded) json =
  match Handler.answer owner.handler json with
    | Ipc.Reply reply -> reply
    | Stream run -> run ignore
    | Subscribe _ -> Ipc.failure (Fail.make Fail.Invalid "no subscriptions")

let request_in owner text =
  Yojson.Safe.to_string
    (match Yojson.Safe.from_string text with
      | exception _ -> Ipc.failure (Fail.make Fail.Invalid "invalid JSON")
      | json -> (
          try reply_in owner json with e -> Ipc.failure (Fail.classify e)))

let status_in (owner : Owner.embedded) =
  let name = Domain_name.to_string owner.domain.name in
  let answer =
    match Handler.call owner.handler (Stats []) with
      | a -> Ok a
      | exception e -> Error (sentence e)
  in
  Tsync_status.Status_text.render ~now:(Unix.gettimeofday ())
    {
      host = Unix.gethostname ();
      domains = R.answered [(name, answer)];
      processes = [];
      uplinks = [];
      jobs = [];
      warnings = [];
    }

let open_in (owner : Owner.embedded) ref_ =
  match Handler.open_version owner.handler ref_ with
    | exception e -> -errno_of e
    | version ->
        let size =
          match version.ended with
            | Some (Published m) -> m.size
            | Some (Staged_edit e) -> e.size
            | None -> 0
        in
        Mutex.protect handles_m (fun () ->
            incr last_handle;
            Hashtbl.replace handles !last_handle { owner; version; size };
            !last_handle)

let find handle =
  Mutex.protect handles_m (fun () -> Hashtbl.find_opt handles handle)

let size handle = match find handle with Some o -> o.size | None -> -ebadf

let read_in handle ~off buffer =
  match find handle with
    | None -> -ebadf
    | Some o -> (
        let (module E : Tsync_sync.Engine.S) = o.owner.engine in
        match E.read o.version ~off ~len:(Bigstring.length buffer) with
          | bytes ->
              let n = Bigstring.length bytes in
              Bigstring.blit ~src:bytes ~src_off:0 ~dst:buffer ~dst_off:0 ~len:n;
              n
          | exception e -> -errno_of e)

let close handle =
  let opened =
    Mutex.protect handles_m (fun () ->
        let o = Hashtbl.find_opt handles handle in
        Hashtbl.remove handles handle;
        o)
  in
  Option.iter
    (fun o ->
      let (module E : Tsync_sync.Engine.S) = o.owner.engine in
      try E.release o.version with _ -> ())
    opened;
  0

(* Every entry is total: a call before boot is a failure like any other. *)
let on_owner name ~failed f =
  match booted_owner name with
    | None ->
        failed (Fail.E (Fail.make Fail.Unprepared (name ^ " is not booted")))
    | Some owner -> ( try Rt.run_sync (fun () -> f owner) with e -> failed e)

(* android §4.1 item 7: a request's burst goes back to the system at once. *)
let request name text =
  let reply =
    on_owner name
      ~failed:(fun e -> Yojson.Safe.to_string (Ipc.failure (Fail.classify e)))
      (fun owner -> request_in owner text)
  in
  Usage.compact_if_grown ();
  reply

let status name = on_owner name ~failed:sentence status_in

let open_ name ref_ =
  on_owner name ~failed:(fun _ -> -eio) (fun o -> open_in o ref_)

let read handle ~off buffer =
  try Rt.run_sync (fun () -> read_in handle ~off buffer) with e -> -errno_of e

module L = Tsync_setup_link.Setup_link

(* setup-link §6.3: the app joins one domain, so each joinable one is offered
   with the server it is reached through. *)
let opened (stored : L.stored) (payload : L.payload) =
  let about =
    match Yojson.Safe.from_string (L.stored_to_string stored) with
      | `Assoc l -> Option.value ~default:(`List []) (List.assoc_opt "about" l)
      | _ -> `List []
  in
  let domains, skipped =
    List.partition_map
      (function
        | L.Joinable ({ backends = b :: _; _ } as d) ->
            Left
              (`Assoc
                 [
                   ("name", `String (Domain_name.to_string d.name));
                   ("url", `String b.url);
                   ("secret", `String b.secret);
                 ])
        | L.Joinable d ->
            Right
              (`Assoc
                 [
                   ("name", `String (Domain_name.to_string d.name));
                   ("reason", `String "it has no backend");
                 ])
        | L.Unusable { name; reason } ->
            Right (`Assoc [("name", `String name); ("reason", `String reason)]))
      payload.entries
  in
  `Assoc
    [
      ("from", `String payload.from);
      ("domains", `List domains);
      ("skipped", `List skipped);
      ("about", about);
    ]

(* android §5, vault §6.4: the caller's half of an unlock; it owns nothing. *)
let vault_derive text =
  let answer =
    try
      let open Yojson.Safe.Util in
      let j = Yojson.Safe.from_string text in
      let field k = to_string (member k j) in
      let b64 =
        Base64.encode_string ~pad:false ~alphabet:Base64.uri_safe_alphabet
      in
      let keks =
        Tsync_vault_verbs.Vault.derive
          ~slots:(to_list (member "slots" j))
          ~secret_key:(field "secretKey") (field "passphrase")
      in
      `Assoc
        [
          ( "keks",
            `Assoc (List.map (fun (id, kek) -> (id, `String (b64 kek))) keks) );
        ]
    with e -> `Assoc [("error", `String (sentence e))]
  in
  Yojson.Safe.to_string answer

let setup_link text =
  let answer =
    match
      Rt.run_sync (fun () ->
          Result.bind (L.link_of_string text) (fun link ->
              Result.bind (L.fetch link) (fun stored ->
                  Result.map (opened stored) (L.open_ link stored))))
    with
      | Ok json -> json
      | Error e -> `Assoc [("error", `String e)]
      | exception e -> `Assoc [("error", `String (sentence e))]
  in
  Yojson.Safe.to_string answer
