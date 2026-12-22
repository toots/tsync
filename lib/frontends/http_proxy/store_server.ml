open Tsync_core
open Tsync_store
open Tsync_http
module W = Tsync_http_proxy_client.Proxy_wire

type route = {
  name : string;
  domain : Domain_name.t;
  secret : string;
  read_only : bool;
  domain_settings : Store.domain_settings;
  wake : unit -> unit;
  store : Store.t;
  share :
    [ `Off
    | `Self of Share_server.t
    | `Member of Composite.t * Composite.member ];
}

let default_max_concurrent = 16
let queue_per_slot = 4

type t = {
  routes : route list;
  listener : Proxy_options.listener option;
  bound : int;
  slots : Rt.Semaphore.t;
  pending : int Atomic.t;
  body_memory : int Atomic.t;
  gates : Watch_gates.t;
  share_slots : Rt.Semaphore.t;
  tallies : (string, int Atomic.t) Hashtbl.t;
  traffic : (string, traffic) Hashtbl.t;  (** per route name *)
  total : traffic;  (** every answer, shares included *)
  in_flight : int Atomic.t;
  epoch : string;  (** uplink-governor A10: drawn at start *)
  mutable push : Push.t option;  (** set once, at creation *)
  mutable uploads : Uploads.t option;  (** set once, at creation *)
}

and traffic = { read : int Atomic.t; written : int Atomic.t }

let tally_names =
  [
    "get";
    "getRange";
    "watch";
    "head";
    "put";
    "putIfAbsent";
    "putIfUnchanged";
    "checksum";
    "delete";
    "getMulti";
    "childrenMulti";
    "deleteMulti";
    "copy";
    "list";
    "shareUrl";
    "chunkSize";
    "maxConcurrency";
    "verified";
    "uploadLimit";
    "uploadStarted";
    "uploadResumed";
    "uploadCommitted";
    "uploadRefused";
    "uploadBytes";
    "pushRegister";
    "pushSent";
    "pushFailed";
    "pushDropped";
    "share";
    "page";
    "stats";
    "domains";
    "unauthorized";
    "notFound";
    "badRequest";
    "tooLarge";
    "busy";
    "error";
  ]

(* §A5: the configured bound, else the tightest store opinion, else the
   default. *)
let derive_bound ?max_concurrent routes =
  match max_concurrent with
    | Some n -> (n, "max_concurrent")
    | None -> (
        match
          List.filter_map
            (fun r ->
              try
                (r.store.capabilities (Key.domain_prefix r.domain))
                  .max_concurrency
              with _ -> None)
            routes
        with
          | [] -> (default_max_concurrent, "default")
          | l -> (List.fold_left min max_int l, "the stores' opinion"))

let count t name = Option.iter Atomic.incr (Hashtbl.find_opt t.tallies name)

let add t name n =
  Option.iter
    (fun a -> ignore (Atomic.fetch_and_add a n))
    (Hashtbl.find_opt t.tallies name)

let create ?max_concurrent ?listener ?push ?uploads routes =
  let bound, origin = derive_bound ?max_concurrent routes in
  Log.info "http-proxy: at most %d data operations at once (%s)" bound origin;
  let t =
    {
      routes;
      listener;
      bound;
      slots = Rt.Semaphore.create ~name:"http-proxy data" bound;
      pending = Atomic.make 0;
      body_memory = Atomic.make 0;
      gates = Watch_gates.create ();
      share_slots =
        Rt.Semaphore.create ~name:"share responses"
          (match listener with Some l -> l.max_share_responses | None -> 64);
      tallies =
        (let h = Hashtbl.create 32 in
         List.iter (fun n -> Hashtbl.replace h n (Atomic.make 0)) tally_names;
         h);
      total = { read = Atomic.make 0; written = Atomic.make 0 };
      in_flight = Atomic.make 0;
      epoch = Ids.hex (Ids.urandom 8);
      push = None;
      uploads = None;
      traffic =
        (let h = Hashtbl.create 4 in
         List.iter
           (fun route ->
             Hashtbl.replace h route.name
               { read = Atomic.make 0; written = Atomic.make 0 })
           routes;
         h);
    }
  in
  t.push <- Option.map (fun make -> make (count t)) push;
  t.uploads <-
    Option.map
      (fun make ->
        make (add t) (fun domain ->
            Option.iter (fun p -> Push.changed p domain) t.push))
      uploads;
  t

let text = Server.text
let empty status = { Server.status; headers = []; body = Empty }

let json ?(status = 200) j =
  {
    Server.status;
    headers = [("content-type", "application/json")];
    body = String (Yojson.Safe.to_string j);
  }

exception Answer of Server.response

let answer r = raise (Answer r)

let bad_request t =
  count t "badRequest";
  answer (text 400 "bad request")

let unauthorized t =
  count t "unauthorized";
  answer (text 401 "unauthorized")

type op =
  | Get of Key.t
  | Range of Key.t * int * int
  | Watch of Key.t * string option * float
  | Head of Key.t
  | Put of Key.t
  | Claim of Key.t
  | Put_if_unchanged of Key.t * string option
      (** the etag the client read, or [None] for no object *)
  | Checksum of Key.t * string
  | Delete of Key.t
  | Get_multi
  | Children_multi
  | Delete_multi
  | Copy of Key.t * Key.t
  | List of Key.prefix * int option
  | List_key of Key.t
  | Share_url of Key.prefix
  | Domain_settings of Key.prefix
  | Max_concurrency of Key.prefix
  | Verified of Key.prefix
  | Upload_limit of Key.prefix
  | Push_register of Key.prefix

let tally = function
  | Get _ -> "get"
  | Range _ -> "getRange"
  | Watch _ -> "watch"
  | Head _ -> "head"
  | Put _ -> "put"
  | Claim _ -> "putIfAbsent"
  | Put_if_unchanged _ -> "putIfUnchanged"
  | Checksum _ -> "checksum"
  | Delete _ -> "delete"
  | Get_multi -> "getMulti"
  | Children_multi -> "childrenMulti"
  | Delete_multi -> "deleteMulti"
  | Copy _ -> "copy"
  | List _ | List_key _ -> "list"
  | Share_url _ -> "shareUrl"
  | Domain_settings _ -> "domainSettings"
  | Max_concurrency _ -> "maxConcurrency"
  | Verified _ -> "verified"
  | Upload_limit _ -> "uploadLimit"
  | Push_register _ -> "pushRegister"

(* §A5: data operations are gated, metadata never waits behind transfers. *)
let is_data = function
  | Get _ | Range _ | Get_multi | Children_multi | Put _ | Put_if_unchanged _
  | Checksum _ ->
      true
  | _ -> false

(* §5: decimal digits only, at most 15. *)
let number s =
  if
    s <> ""
    && String.length s <= 15
    && String.for_all (fun c -> c >= '0' && c <= '9') s
  then int_of_string_opt s
  else None

let wait_seconds s =
  let ok =
    s <> ""
    && String.for_all (fun c -> (c >= '0' && c <= '9') || c = '.') s
    && List.length (String.split_on_char '.' s) <= 2
    && s.[0] <> '.'
  in
  if not ok then None
  else Option.map (fun f -> Float.min f W.watch_max) (float_of_string_opt s)

let if_absent = function
  | "1" -> Some true
  | v -> (
      match String.lowercase_ascii v with
        | "true" | "yes" | "on" -> Some true
        | "0" | "false" | "no" | "off" -> Some false
        | _ -> None)

let parse_op t (r : Server.request) params =
  let param k = List.assoc_opt k params in
  let key s =
    match Key.of_string s with Some k -> k | None -> bad_request t
  in
  let prefix s =
    match Key.prefix_of_string s with Some p -> p | None -> bad_request t
  in
  let only allowed =
    if List.exists (fun (k, _) -> not (List.mem k allowed)) params then
      bad_request t
  in
  let needs_prefix () =
    only ["prefix"];
    prefix (Option.value ~default:"" (param "prefix"))
  in
  match (r.meth, String.split_on_char '/' r.path) with
    | meth, [""; "o"; enc] -> (
        let k =
          match W.decode_key enc with Some k -> k | None -> bad_request t
        in
        match meth with
          | "GET" -> (
              match (param "wait", param "offset", param "length") with
                | Some w, None, None ->
                    only ["wait"; "last_seen"];
                    let w =
                      match wait_seconds w with
                        | Some w -> w
                        | None -> bad_request t
                    in
                    Watch (k, param "last_seen", w)
                | None, Some o, Some l -> (
                    only ["offset"; "length"];
                    match (number o, number l) with
                      | Some o, Some l when l >= 1 -> Range (k, o, l)
                      | _ -> bad_request t)
                | None, None, None ->
                    only [];
                    Get k
                | _ -> bad_request t)
          | "HEAD" ->
              only [];
              Head k
          | "PUT" -> (
              only ["if_absent"; "if_match"; "if_none_match"];
              match
                (param "if_absent", param "if_match", param "if_none_match")
              with
                | None, None, None -> Put k
                | Some v, None, None -> (
                    match if_absent v with
                      | Some true -> Claim k
                      | Some false -> Put k
                      | None -> bad_request t)
                | None, Some etag, None when etag <> "" ->
                    Put_if_unchanged (k, Some etag)
                | None, None, Some "1" -> Put_if_unchanged (k, None)
                | _ -> bad_request t)
          | "DELETE" ->
              only [];
              Delete k
          | _ -> answer (text 405 "method not allowed"))
    | "GET", [""; "checksum"; enc] -> (
        only ["algo"];
        let k =
          match W.decode_key enc with Some k -> k | None -> bad_request t
        in
        match param "algo" with
          | Some algo when Checksum.known algo -> Checksum (k, algo)
          | _ -> bad_request t)
    | "POST", [""; "get-multi"] ->
        only [];
        Get_multi
    | "POST", [""; "children-multi"] ->
        only [];
        Children_multi
    | "POST", [""; "delete-multi"] ->
        only [];
        Delete_multi
    | "POST", [""; "copy"] -> (
        only ["src"; "dst"];
        match (param "src", param "dst") with
          | Some s, Some d -> Copy (key s, key d)
          | _ -> bad_request t)
    | "GET", [""; "list"] -> (
        only ["mode"; "prefix"; "max_keys"];
        if param "mode" <> Some "all" then bad_request t;
        let raw = Option.value ~default:"" (param "prefix") in
        let max_keys =
          Option.map
            (fun n -> match number n with Some n -> n | None -> bad_request t)
            (param "max_keys")
        in
        match (Key.prefix_of_string raw, Key.of_string raw) with
          | Some p, _ -> List (p, max_keys)
          | None, Some k -> List_key k
          | None, None -> bad_request t)
    | "GET", [""; "share-url"] -> Share_url (needs_prefix ())
    | "GET", [""; "domain-settings"] -> Domain_settings (needs_prefix ())
    | "GET", [""; "max-concurrency"] -> Max_concurrency (needs_prefix ())
    | "GET", [""; "verified"] -> Verified (needs_prefix ())
    | "GET", [""; "upload-limit"] -> Upload_limit (needs_prefix ())
    | "POST", [""; "push-register"] -> Push_register (needs_prefix ())
    | _ ->
        count t "notFound";
        answer (text 404 "not found")

let key_names = function
  | Get k
  | Range (k, _, _)
  | Watch (k, _, _)
  | Head k
  | Put k
  | Claim k
  | Put_if_unchanged (k, _)
  | Checksum (k, _)
  | Delete k ->
      [Key.to_string k]
  | Copy (s, d) -> [Key.to_string s; Key.to_string d]
  | List_key k -> [Key.to_string k]
  | List (p, _)
  | Share_url p
  | Domain_settings p
  | Max_concurrency p
  | Verified p
  | Upload_limit p
  | Push_register p ->
      [Key.prefix_to_string p]
  | Get_multi | Children_multi | Delete_multi -> []

(* §A4.3, security §5.2: the first name picks the route, every name must lie
   in it; nothing is narrowed. *)
let within r name =
  List.exists
    (fun root -> String.starts_with ~prefix:(Key.prefix_to_string root) name)
    (Key.roots r.domain)

let route_for t names =
  match names with
    | [] -> None
    | first :: _ -> (
        match List.find_opt (fun r -> within r first) t.routes with
          | Some r when List.for_all (within r) names -> Some r
          | _ -> None)

let share_space = Key.prefix_to_string Key.shares
let in_share_space name = String.starts_with ~prefix:share_space name

(* security §6.4: [tsync/shares/<token>] is a manifest, anything deeper a cache
   artifact. *)
let is_manifest_name name =
  in_share_space name
  && not
       (String.contains
          (String.sub name
             (String.length share_space)
             (String.length name - String.length share_space))
          '/')

(* §A4.3: where a route's share-space operations go. *)
let share_store route =
  match route.share with
    | `Member (_, (m : Composite.member)) -> m.store
    | `Off | `Self _ -> route.store

let stored_domain route name =
  match Option.bind (Key.of_string name) (share_store route).get_opt with
    | Some b -> Share_server.manifest_domain (Bigstring.to_string b)
    | None -> None

let owning t name =
  List.filter (fun r -> stored_domain r name = Some r.domain) t.routes

let held_anywhere t name =
  List.exists
    (fun r ->
      match Key.of_string name with
        | Some k -> (share_store r).head_opt k <> None
        | None -> false)
    t.routes

(* security §6.4: a domain's share cache is a root of the domain, as its tree
   is: every name of an operation in one domain's cache, and the route of that
   domain alone serves it. *)
let cache_routes t names =
  match names with
    | first :: _ -> (
        match Key.share_cache_domain first with
          | Some d
            when List.for_all
                   (fun n ->
                     Option.equal Domain_name.equal (Key.share_cache_domain n)
                       (Some d))
                   names ->
              List.filter (fun r -> Domain_name.equal r.domain d) t.routes
          | _ -> [])
    | [] -> []

let cache_kind name =
  Option.bind (Key.share_cache_domain name) (fun d ->
      Option.map fst (Key.cache_artifact d name))

(* security §6.4: a preview image is written only valid, and a site record only
   by a share server, to its own store. *)
let refused_cache_write op body names =
  match (op, names) with
    | (Put _ | Claim _ | Put_if_unchanged _), [name] -> (
        match cache_kind name with
          | Some `Preview -> not (Share_preview.valid body)
          | Some `Site -> true
          | _ -> false)
    | Copy _, [_; dst] -> (
        match cache_kind dst with Some (`Preview | `Site) -> true | _ -> false)
    | _ -> false

(* The routes that may serve a share-space operation, before any signature. *)
let share_candidates t op body names =
  if not (List.for_all in_share_space names) then []
  else if List.exists (fun n -> Key.share_cache_domain n <> None) names then
    if refused_cache_write op body names then [] else cache_routes t names
  else (
    match (op, names) with
      | (Get_multi | Children_multi | Delete_multi | Copy _), _ -> []
      | (Put _ | Claim _ | Put_if_unchanged _), [name]
        when is_manifest_name name -> (
          match Share_server.manifest_domain (Bigstring.to_string body) with
            | None -> []
            | Some d ->
                List.filter
                  (fun r ->
                    Domain_name.equal r.domain d
                    &&
                      match stored_domain r name with
                      | None -> true
                      | Some held -> Domain_name.equal held d)
                  t.routes)
      | _, [name] when is_manifest_name name ->
          let owning = owning t name in
          if owning <> [] then owning
          else if held_anywhere t name then []
          else t.routes
      | ( ( List _ | Share_url _ | Domain_settings _ | Max_concurrency _
          | Verified _ | Upload_limit _ | Push_register _ ),
          _ ) ->
          t.routes
      | _ -> [])

(* security §6.4: a listing of the share space holds the route's own cache
   alone, never a manifest nor another domain's cache. *)
let listed route p (e : Store.entry) =
  (not (in_share_space (Key.prefix_to_string p)))
  || Key.under (Key.share_cache_of route.domain) e.key

let bulk_names t body =
  match Yojson.Safe.from_string (Bigstring.to_string body) with
    | `List (_ :: _ as l) when List.length l <= W.bulk_keys_max ->
        List.map (function `String s -> s | _ -> bad_request t) l
    | _ -> bad_request t
    | exception Yojson.Json_error _ -> bad_request t

let header (r : Server.request) k = Codec.header r.headers k

let signed_target (r : Server.request) params =
  if params = [] then r.path else r.path ^ "?" ^ W.canonical_query params

let verifies (r : Server.request) params body secret =
  match (header r "x-tsync-timestamp", header r "x-tsync-signature") with
    | Some timestamp, Some signature ->
        W.verify ~secret ~meth:r.meth ~target:(signed_target r params)
          ~timestamp ~signature body
        || W.verify ~secret ~meth:r.meth ~target:r.target ~timestamp ~signature
             body
    | _ -> false

(* wire §3.5. A streamed body is produced twice, so its writer must give the
   same bytes each time. *)
let signed (r : Server.request) secret (response : Server.response) =
  match (header r W.answer_header, header r "x-tsync-signature") with
    | Some "signed", Some request ->
        let hash =
          match response.body with
            | _ when r.meth = "HEAD" -> W.body_hash Bigstring.empty
            | Empty -> W.body_hash Bigstring.empty
            | String s -> W.body_hash (Bigstring.of_string s)
            | Bigstring bytes | Held { bytes; _ } -> W.body_hash bytes
            | Stream { write; _ } -> W.pieces_hash write
        in
        let signature =
          W.answer_signature ~secret ~request ~status:response.status
            ~headers:response.headers hash
        in
        {
          response with
          headers = (W.answer_signature_header, signature) :: response.headers;
        }
    | _ -> response

let fresh (r : Server.request) =
  match header r "x-tsync-timestamp" with
    | Some ts -> W.fresh ~now:(Unix.gettimeofday ()) ts
    | None -> false

let push_register_body = 4096

let body_limit t op =
  let l = t.listener in
  match op with
    | Put _ | Claim _ | Put_if_unchanged _ ->
        Option.fold
          ~none:(256 * 1024 * 1024)
          ~some:(fun (l : Proxy_options.listener) -> l.max_put_body)
          l
    | Get_multi | Children_multi | Delete_multi ->
        Option.fold ~none:(1024 * 1024)
          ~some:(fun (l : Proxy_options.listener) -> l.max_bulk_body)
          l
    | Push_register _ -> push_register_body
    | _ -> 0

let max_body_memory t =
  Option.fold
    ~none:(1024 * 1024 * 1024)
    ~some:(fun (l : Proxy_options.listener) -> l.max_body_memory)
    t.listener

(* The slot leaves with the answer's last byte, not with the answer's value:
   a body still to write is as much in flight as one being read (C-2.5). *)
let held_until_written (r : Server.response) release =
  match r.body with
    | Empty | String _ ->
        release ();
        r
    | Bigstring bytes -> { r with body = Held { bytes; finally = release } }
    | Held h ->
        {
          r with
          body =
            Held
              {
                h with
                finally = (fun () -> Fun.protect ~finally:release h.finally);
              };
        }
    | Stream s ->
        {
          r with
          body =
            Stream
              {
                s with
                finally = (fun () -> Fun.protect ~finally:release s.finally);
              };
        }

(* §A5: past the bound, a bounded queue; past the queue, 503 at once. *)
let admitted t f =
  if Atomic.fetch_and_add t.pending 1 >= t.bound * (1 + queue_per_slot) then (
    Atomic.decr t.pending;
    count t "busy";
    answer (text 503 "busy"))
  else (
    (match Rt.Semaphore.acquire t.slots with
      | () -> ()
      | exception e ->
          Atomic.decr t.pending;
          raise e);
    let released = Atomic.make false in
    let release () =
      if not (Atomic.exchange released true) then (
        Rt.Semaphore.release t.slots;
        Atomic.decr t.pending)
    in
    match f () with
      | r -> held_until_written r release
      | exception e ->
          release ();
          raise e)

(* A body arrives within a minute plus a second per 16 KiB: a slow uplink fits,
   a drip holding reserved memory does not. *)
let body_deadline n = 60. +. (float_of_int n /. 16384.)

(* security §11: bodies are reserved from their declared length before a byte
   is read. *)
let read_within t (r : Server.request) read_body limit =
  match r.body_length with
    | `Length 0 -> Bigstring.empty
    | `Length n when n > limit ->
        count t "tooLarge";
        answer (text 413 "too large")
    | _ when limit = 0 -> bad_request t
    | length ->
        let reserve = match length with `Length n -> n | _ -> limit in
        if
          Atomic.fetch_and_add t.body_memory reserve + reserve
          > max_body_memory t
        then (
          ignore (Atomic.fetch_and_add t.body_memory (-reserve));
          count t "busy";
          answer (text 503 "busy"));
        Fun.protect
          ~finally:(fun () ->
            ignore (Atomic.fetch_and_add t.body_memory (-reserve)))
          (fun () ->
            try
              Rt.with_timeout (body_deadline reserve) (fun () ->
                  read_body ~limit)
            with
              | Server.Body_too_large ->
                  count t "tooLarge";
                  answer (text 413 "too large")
              | Rt.Timeout -> answer (text 408 "body too slow"))

(* §A4.6: [write] given the body to store, marked pending while the member may
   lack what the share names. *)
let put_shared t route k body write =
  let name = Key.to_string k and text = Bigstring.to_string body in
  match route.share with
    | `Member (composite, (m : Composite.member))
      when is_manifest_name name
           && Result.is_error
                (Tsync_setup_link.Setup_link.stored_of_string text) ->
        if Share_manifest.decode text = None then bad_request t;
        Composite.put_share composite m ~token:(Key.leaf k) text (fun body ->
            write (Bigstring.of_string body))
    | _ -> write body

(* §A4.5: a share manifest may be written on a read-only route. *)
let writable route k =
  if route.read_only && not (Key.under Key.shares k) then
    answer (text 403 "read-only domain")

(* §A6, failure-model §7.4: permanent kinds are 409 with their name, the
   backend's own throttling 503, the rest 500. *)
let store_failure t (f : Fail.t) =
  if f.kind = Load then (
    (* The backend said later: the peer backs off instead of counting a
       failure of this link. *)
    count t "busy";
    Log.info "http-proxy: %s" f.reason;
    text 503 f.reason)
  else if Fail.retryable f.kind || f.kind = Unexplained || f.kind = Deadline
  then (
    count t "error";
    Log.err "http-proxy: %s" f.reason;
    text 500 f.reason)
  else (
    Log.info "http-proxy: %s" f.reason;
    let body =
      match f.kind with
        | Missing_chunks l -> String.concat "\n" ("missing chunks" :: l) ^ "\n"
        | _ -> f.reason ^ "\n"
    in
    {
      Server.status = 409;
      headers =
        [
          ("content-type", "text/plain; charset=utf-8");
          ("x-tsync-kind", Option.value ~default:"other" (Fail.wire_kind f.kind));
        ];
      body = String body;
    })

(* §A8: decided from listed sizes before any body is read. *)
let children route prefixes =
  let rec go taken total acc = function
    | [] -> List.rev acc
    | p :: rest ->
        let listing = route.store.list_prefix p in
        let children =
          List.filter
            (fun (e : Store.entry) ->
              Key.is_child_of ~namespace:p e.key
              && not (Key.is_internal_leaf (Key.leaf e.key)))
            listing
        in
        let size =
          List.fold_left (fun n (e : Store.entry) -> n + e.size) 0 children
        in
        if size > W.bulk_answer_budget then go taken total acc rest
        else if taken && total + size > W.bulk_answer_budget then List.rev acc
        else (
          let bodies =
            Rt.map_bounded ~width:8
              (fun (e : Store.entry) -> (e.key, route.store.get_opt e.key))
              children
          in
          go true (total + size)
            ({ Store.prefix = p; listing; bodies } :: acc)
            rest)
  in
  go false 0 [] prefixes

(* §A4.7: the entry's author is not pushed to. *)
let changed push domain body =
  match Yojson.Safe.from_string (Bigstring.to_string body) with
    | `Assoc l -> (
        match List.assoc_opt "author" l with
          | Some (`String author) -> Push.changed ~author push domain
          | _ -> ())
    | _ | (exception Yojson.Json_error _) -> ()

let execute ?(partial = false) t route op body =
  let s = route.store in
  let bs = Bigstring.of_string in
  match op with
    | Get k -> (
        (* memory.md M.2: a mapped body's pages leave this process once it is
           written, not when a major collection finalizes it. *)
          match s.get_opt k with
          | Some b ->
              {
                Server.status = 200;
                headers = [];
                body =
                  Held
                    { bytes = b; finally = (fun () -> Fs.drop_mapped_pages b) };
              }
          | None -> empty 404)
    | Range (k, o, l) -> (
        match s.get_range k o l with
          | Some b -> { Server.status = 200; headers = []; body = Bigstring b }
          | None -> empty 404)
    | Head k -> (
        match s.head_opt k with
          | Some e ->
              {
                Server.status = 200;
                headers =
                  [
                    ("x-tsync-size", string_of_int e.size);
                    ( "x-tsync-last-modified",
                      Printf.sprintf "%.6f" e.last_modified );
                  ]
                  @ Option.fold ~none:[]
                      ~some:(fun t -> [("x-tsync-etag", t)])
                      e.etag
                  @ Option.fold ~none:[]
                      ~some:(fun c ->
                        [("x-tsync-checksum", Checksum.to_string c)])
                      e.checksum;
                body = Empty;
              }
          | None -> empty 404)
    | Put k ->
        writable route k;
        put_shared t route k body (s.put k);
        empty 200
    | Claim k -> (
        writable route k;
        match put_shared t route k body (s.put_if_absent k) with
          | Won ->
              (* publication §4.6: the serving owner projects the entry. *)
              if Key.under (Key.log route.domain) k then (
                Rt.spawn ~name:"wake the owner" route.wake;
                Option.iter
                  (fun push ->
                    Rt.spawn ~name:"push" (fun () ->
                        changed push route.domain body))
                  t.push);
              { Server.status = 200; headers = []; body = Bigstring body }
          (* §A4.6: a claim sent again finds its own manifest, marked. *)
          | Held b
            when in_share_space (Key.to_string k)
                 && Share_manifest.same (Bigstring.to_string b)
                      (Bigstring.to_string body) ->
              { Server.status = 200; headers = []; body = Bigstring body }
          | Held b -> { Server.status = 200; headers = []; body = Bigstring b })
    | Put_if_unchanged (k, etag) -> (
        writable route k;
        let expected =
          Option.map
            (fun etag ->
              {
                Store.key = k;
                size = 0;
                last_modified = 0.;
                etag = Some etag;
                checksum = None;
              })
            etag
        in
        match
          put_shared t route k body (fun body ->
              s.put_if_unchanged k body expected)
        with
          | Written -> empty 200
          | Changed -> empty 412)
    | Checksum (k, algo) -> (
        match s.compute_checksum k algo with
          | Some c ->
              {
                Server.status = 200;
                headers = [("content-type", "text/plain")];
                body = String (Checksum.to_string c);
              }
          | None -> empty 404)
    | Delete k ->
        writable route k;
        if s.delete k then empty 200 else empty 204
    | Watch (k, last_seen, wait) ->
        if not (Key.equal k (Key.cursor route.domain)) then bad_request t;
        let status =
          match
            Watch_gates.wait t.gates ~route:route.name ~store:s k ~last_seen
              ~wait
          with
            | `Changed -> 200
            | `Unchanged -> 204
        in
        { Server.status; headers = [("x-tsync-watched", "1")]; body = Empty }
    | Get_multi ->
        let keys = List.map Key.v (bulk_names t body) in
        (* §8.3: eight at a time; for a client that takes a partial answer,
           no further once the answer holds [bulk_answer_budget]. *)
        let rec read acc total keys =
          if keys = [] || (partial && total >= W.bulk_answer_budget) then
            List.rev acc
          else (
            let now, later = Pages.take 8 keys in
            let got = Rt.map_bounded ~width:8 s.get_opt now in
            read (List.rev_append got acc)
              (List.fold_left
                 (fun n b -> n + Option.fold ~none:0 ~some:Bigstring.length b)
                 total got)
              later)
        in
        let bodies = read [] 0 keys in
        {
          Server.status = 200;
          headers = [];
          body = Bigstring (W.encode_bodies bodies);
        }
    | Children_multi ->
        let prefixes = List.map Key.prefix (bulk_names t body) in
        if List.length prefixes > W.bulk_folders_max then bad_request t;
        {
          Server.status = 200;
          headers = [];
          body = Bigstring (W.encode_folders (children route prefixes));
        }
    | Delete_multi ->
        let keys = List.map Key.v (bulk_names t body) in
        if route.read_only then answer (text 403 "read-only domain");
        s.delete_multi keys;
        empty 200
    | Copy (src, dst) ->
        writable route dst;
        s.copy src dst;
        empty 200
    | List (p, max_keys) ->
        let entries =
          (if max_keys = Some 0 then [] else s.list_prefix ?max_keys p)
          |> List.filter (listed route p)
        in
        {
          Server.status = 200;
          headers = [("content-type", "application/json")];
          body =
            Server.stream (fun write ->
                W.listing_pieces entries (fun s -> write (bs s)));
        }
    | List_key k ->
        {
          Server.status = 200;
          headers = [("content-type", "application/json")];
          body =
            Bigstring (bs (W.listing_to_json (Option.to_list (s.head_opt k))));
        }
    | Share_url p -> (
        let url (store : Store.t) =
          match (store.capabilities p).share_url with
            | Some u -> json (`Assoc [("url", `String u)])
            | None -> text 404 "no share endpoint"
        in
        match route.share with
          | `Self _ -> json (`Assoc [("self", `Bool true)])
          | `Member (_, m) -> url m.store
          | `Off -> url s)
    | Domain_settings _ ->
        json (Store.domain_settings_to_json route.domain_settings)
    | Max_concurrency _ -> json (`Assoc [("maxConcurrency", `Int t.bound)])
    | Verified p ->
        let caps = s.capabilities p in
        json
          (`Assoc
             [("verified", `Bool caps.verified); ("gated", `Bool caps.gated)])
    | Upload_limit _ -> (
        match t.uploads with
          | Some u when Uploads.takes u route.domain ->
              json (`Assoc [("uploadLimit", `Int Uploads.max_upload_size)])
          | _ -> text 404 "no uploads")
    | Push_register _ -> (
        match t.push with
          | None -> text 404 "not found"
          | Some push -> (
              match
                Push.parse_registration ~now:(Unix.gettimeofday ())
                  (Bigstring.to_string body)
              with
                | Some r ->
                    Push.register push route.domain r;
                    json (`Assoc [])
                | None -> bad_request t))

(* §A12: bytes clients wrote in request bodies and read in answers, per route
   and for the whole listener. *)
let count_bytes counters ~written (response : Server.response) =
  let add get n =
    List.iter (fun c -> ignore (Atomic.fetch_and_add (get c) n)) counters
  in
  add (fun c -> c.written) written;
  match response.body with
    | Empty -> response
    | String s ->
        add (fun c -> c.read) (String.length s);
        response
    | Bigstring b | Held { bytes = b; _ } ->
        add (fun c -> c.read) (Bigstring.length b);
        response
    | Stream s ->
        {
          response with
          body =
            Stream
              {
                s with
                write =
                  (fun write ->
                    s.write (fun chunk ->
                        add (fun c -> c.read) (Bigstring.length chunk);
                        write chunk));
              };
        }

let counted t route body response =
  count_bytes
    (t.total :: Option.to_list (Hashtbl.find_opt t.traffic route.name))
    ~written:(Bigstring.length body) response

let verified_routes t (r : Server.request) params =
  if not (fresh r) then []
  else
    List.filter
      (fun route -> verifies r params Bigstring.empty route.secret)
      t.routes

let presented t route : Tsync_status.Status_report.presented =
  let traffic = Hashtbl.find_opt t.traffic route.name in
  {
    domain = route.name;
    frontend =
      {
        kind = "http-proxy";
        pid = Some (Pid.self ());
        mount = None;
        port =
          Option.map (fun (l : Proxy_options.listener) -> l.port) t.listener;
        open_handles = None;
        bytes_read = Option.map (fun c -> Atomic.get c.read) traffic;
        bytes_written = Option.map (fun c -> Atomic.get c.written) traffic;
        shared = true;
        read_only = Some route.read_only;
        shares =
          Some
            (match route.share with
              | `Self _ -> true
              | `Off | `Member _ -> false);
        unanswered = false;
        unpresented = None;
        untaken = None;
        pending_folders = None;
      };
  }

module R = Tsync_status.Status_report

let listener_report t : R.listener =
  {
    port = Option.map (fun (l : Proxy_options.listener) -> l.port) t.listener;
    tls = (match t.listener with Some l -> l.tls <> None | None -> false);
    in_flight = Atomic.get t.in_flight;
    data_in_flight = Atomic.get t.pending;
    shares_in_flight =
      (let _, held, _, _ = Rt.Semaphore.stats t.share_slots in
       held);
    shares_max =
      (let _, _, _, width = Rt.Semaphore.stats t.share_slots in
       width);
    bytes_read = Atomic.get t.total.read;
    bytes_written = Atomic.get t.total.written;
    requests =
      List.map
        (fun n -> (n, Atomic.get (Hashtbl.find t.tallies n)))
        (List.sort compare tally_names);
  }

let self_report t routes =
  Tsync_status.Self_report.self ~listener:(listener_report t)
    ~role:"store-server"
    ~serves:(List.map (fun r -> r.name) routes)
    ()

(* §A10: each route's owner answers for its domain within the collector's
   deadline, and this listener's entry joins each section; a silent owner is
   reported unanswered. *)
let collect t ~arg routes =
  let asked =
    Rt.map_concurrently
      (fun route ->
        ( route,
          match
            Tsync_protocol.Protocol.call ~timeout:Tsync_ipc.Ipc.request_deadline
              ~domain:route.name
              (Tsync_config.Paths.owner_socket route.domain)
              (Stats ("frontend" :: arg))
          with
            | (a : R.answer) -> Ok a
            | exception e -> Error (Fail.classify e).reason ))
      routes
  in
  let domains =
    R.with_presented
      (R.answered (List.map (fun (route, a) -> (route.name, a)) asked))
      (List.map (presented t) routes)
  in
  let owners =
    List.map
      (fun (route, a) ->
        match a with
          | Ok (a : R.answer) ->
              {
                R.role = "owner";
                pid = Some a.self.server.pid;
                serves = [route.name];
                error = None;
                self = Some a.self;
              }
          | Error e ->
              {
                R.role = "owner";
                pid = None;
                serves = [route.name];
                error = Some e;
                self = None;
              })
      asked
  in
  (domains, owners)

(* [totals=1|exact] and [reload=1], as the status report's arguments. *)
let totals_arg params =
  match List.assoc_opt "totals" params with
    | Some "exact" ->
        "totals" :: "exact"
        ::
        (if List.assoc_opt "reload" params = Some "1" then ["reload"] else [])
    | Some "1" ->
        "totals"
        ::
        (if List.assoc_opt "reload" params = Some "1" then ["reload"] else [])
    | _ -> []

let listener_endpoint t (r : Server.request) params =
  match (r.meth, r.path) with
    | "GET", ("/" | "/index.html") ->
        {
          Server.status = 200;
          headers =
            [
              ("content-type", "text/html; charset=utf-8");
              ("x-content-type-options", "nosniff");
              ("referrer-policy", "no-referrer");
              ("content-security-policy", "frame-ancestors 'none'");
              ("cache-control", "no-store");
            ];
          body = String Status_page.html;
        }
    | "GET", "/domains" -> (
        count t "domains";
        match verified_routes t r params with
          | [] -> unauthorized t
          | routes ->
              signed r (List.hd routes).secret
              @@ json
                   (`Assoc
                      [
                        ( "domains",
                          `List
                            (List.map
                               (fun route ->
                                 `Assoc
                                   [
                                     ("name", `String route.name);
                                     ("readOnly", `Bool route.read_only);
                                   ])
                               routes) );
                      ]))
    | "GET", ("/stats" | "/api/v1/stats") -> (
        count t "stats";
        match verified_routes t r params with
          | [] -> unauthorized t
          | routes ->
              let domains, owners = collect t ~arg:(totals_arg params) routes in
              let self = self_report t routes in
              let machine : R.machine =
                {
                  host = Unix.gethostname ();
                  domains;
                  processes =
                    {
                      role = "store-server";
                      pid = Some self.server.pid;
                      serves = self.server.serves;
                      error = None;
                      self = Some self;
                    }
                    :: owners;
                  uplinks = [];
                  jobs = [];
                  warnings = [];
                }
              in
              signed r (List.hd routes).secret
                (if r.path = "/stats" then
                   text 200
                     (Tsync_status.Status_text.render
                        ~now:(Unix.gettimeofday ()) machine)
                 else json (R.machine_to_yojson machine)))
    | _ -> raise Not_found

(* §A9.8: a thumbnailer reads a share through this listener, on loopback when
   it listens on every address. *)
let self_url (l : Proxy_options.listener) =
  let host =
    match l.binds with
      | [] | "0.0.0.0" :: _ -> "127.0.0.1"
      | "::" :: _ -> "[::1]"
      | a :: _ when String.contains a ':' -> "[" ^ a ^ "]"
      | a :: _ -> a
  in
  Printf.sprintf "%s://%s:%d"
    (if l.tls = None then "http" else "https")
    host l.port

let listener_tls t =
  match t.listener with Some l -> l.tls <> None | None -> false

let sharing t =
  List.filter_map
    (fun route ->
      match route.share with `Self s -> Some s | `Off | `Member _ -> None)
    t.routes

let sites t = Option.bind t.listener (fun l -> l.sites)

(* §A9.9: one route's answer is not enough, since the token may be another
   domain's whose store cannot be read now. *)
let remove_site_if_gone t (sites : Proxy_options.sites) token =
  match
    let sharing = sharing t in
    if
      sharing <> []
      && Fs.is_dir (Share_server.site_dir sites token)
      && List.for_all
           (fun s -> Share_server.share_state s token = `Gone)
           sharing
    then (
      Log.info "share: removing the published site of a share that is gone";
      Share_server.remove_site sites token)
  with
    | () -> ()
    | exception ((Fail.E _ | Unix.Unix_error _) as e) ->
        Log.err "share: removing a published site: %s" (Printexc.to_string e)

let sweep_sites t =
  Option.iter
    (fun (sites : Proxy_options.sites) ->
      match Fs.readdir_opt sites.root with
        | names ->
            List.iter
              (fun name ->
                if Key.share name <> None then remove_site_if_gone t sites name)
              (Option.value ~default:[] names)
        | exception ((Fail.E _ | Unix.Unix_error _) as e) ->
            Log.err "share: sweeping %s: %s" sites.root (Printexc.to_string e))
    (sites t)

(* §A9.1: with several share-serving routes, the one whose domain the token's
   manifest names answers, else the first, so its refusal is the answer. *)
let serve_share t (r : Server.request) params rest =
  let sharing = sharing t in
  if sharing = [] then (
    count t "notFound";
    answer (text 404 "not found"));
  if r.meth <> "GET" && r.meth <> "HEAD" then
    answer (text 405 "method not allowed");
  let token, sub =
    match String.index_opt rest '/' with
      | Some i ->
          ( String.sub rest 0 i,
            String.sub rest (i + 1) (String.length rest - i - 1) )
      | None -> (rest, "")
  in
  let share =
    match sharing with
      | [s] -> s
      | first :: _ -> (
          match
            List.find_opt (fun s -> Share_server.claims s token) sharing
          with
            | Some s -> s
            | None -> first)
      | [] -> assert false
  in
  count t "share";
  if not (Rt.Semaphore.try_acquire t.share_slots) then (
    count t "busy";
    answer (text 503 "busy"));
  let max_zip_members =
    match t.listener with Some l -> l.max_zip_members | None -> 100_000
  in
  match
    Share_server.handle
      ?self:(Option.map self_url t.listener)
      ?sites:(sites t) share ~tls:(listener_tls t) ~max_zip_members r ~token
      ~sub params
    |> count_bytes [t.total] ~written:0
  with
    | { status = 404 | 410; _ } as response when sites t <> None ->
        Fun.protect
          ~finally:(fun () -> Rt.Semaphore.release t.share_slots)
          (fun () -> remove_site_if_gone t (Option.get (sites t)) token);
        response
    | { body = Stream s; _ } as response ->
        {
          response with
          body =
            Stream
              {
                s with
                finally =
                  (fun () ->
                    Fun.protect
                      ~finally:(fun () -> Rt.Semaphore.release t.share_slots)
                      s.finally);
              };
        }
    | response ->
        Rt.Semaphore.release t.share_slots;
        response
    | exception e ->
        Rt.Semaphore.release t.share_slots;
        raise e

(* setup-link §7: the first route whose share store holds a setup link naming
   its domain, whatever its [shares]. *)
let serve_setup t (r : Server.request) params rest =
  if r.meth <> "GET" && r.meth <> "HEAD" then
    answer (text 405 "method not allowed");
  count t "page";
  let held route k =
    Option.bind ((share_store route).get_opt k) (fun body ->
        match
          Tsync_setup_link.Setup_link.stored_of_string
            (Bigstring.to_string body)
        with
          | Ok s when Domain_name.equal s.domain route.domain -> Some s
          | _ -> None)
  in
  let token, what =
    match String.split_on_char '/' rest with
      | [token] when List.assoc_opt "json" params = Some "1" -> (token, `Json)
      | [token] -> (token, `Page)
      | [token; "preview"] -> (token, `Preview)
      | _ -> ("", `Page)
  in
  Setup_page.answer
    ~origin:(Share_server.origin ~tls:(listener_tls t) r)
    ~token what
    (Option.bind (Key.share token) (fun k ->
         List.find_map (fun route -> held route k) t.routes))

let route (r : Server.request) =
  let after prefix =
    let n = String.length prefix in
    if String.starts_with ~prefix r.path then
      Some (String.sub r.path n (String.length r.path - n))
    else None
  in
  match (after "/s/", after "/join/") with
    | Some rest, _ -> `Share rest
    | None, Some rest -> `Setup rest
    | None, None -> `Api

(* The wire's processing order (backends/http-proxy §6.1). *)
let answer_request t (r : Server.request) read_body route =
  Atomic.incr t.in_flight;
  Fun.protect ~finally:(fun () -> Atomic.decr t.in_flight) @@ fun () ->
  try
    match route with
      | `Share rest ->
          serve_share t r
            (Option.value ~default:[] (W.parse_query r.query))
            rest
      | `Setup rest ->
          serve_setup t r
            (Option.value ~default:[] (W.parse_query r.query))
            rest
      | `Api -> (
          let params =
            match W.parse_query r.query with
              | Some p -> p
              | None -> bad_request t
          in
          match listener_endpoint t r params with
            | response -> response
            | exception Not_found -> (
                let op = parse_op t r params in
                count t (tally op);
                let limit = body_limit t op in
                (match r.body_length with
                  | `Length n when n > limit && limit > 0 ->
                      count t "tooLarge";
                      answer (text 413 "too large")
                  | `Length n when n > 0 && limit = 0 -> bad_request t
                  | _ -> ());
                if not (fresh r) then unauthorized t;
                let names = key_names op in
                let candidates body names =
                  match names with
                    | first :: _ when in_share_space first ->
                        share_candidates t op body names
                    | _ -> Option.to_list (route_for t names)
                in
                let authorised body names =
                  match
                    List.find_opt
                      (fun route -> verifies r params body route.secret)
                      (candidates body names)
                  with
                    | None -> unauthorized t
                    | Some route -> route
                in
                (* The body is read and its signature checked before a data slot
               is taken, so an unsigned body cannot hold one while it drips. *)
                let route, body, names =
                  match op with
                    | Get_multi | Children_multi | Delete_multi ->
                        let body = read_within t r read_body limit in
                        let names = bulk_names t body in
                        (authorised body names, body, names)
                    | _ ->
                        (match names with
                          | first :: _ when in_share_space first -> ()
                          | _ -> if route_for t names = None then unauthorized t);
                        let body = read_within t r read_body limit in
                        (authorised body names, body, names)
                in
                let route =
                  match names with
                    | first :: _ when in_share_space first ->
                        { route with store = share_store route }
                    | _ -> route
                in
                let go () =
                  let partial =
                    Codec.header r.headers W.partial_header = Some "1"
                  in
                  (* Signed before it is counted: hashing a streamed body
                     produces it once more, which is not traffic. *)
                  try
                    counted t route body
                      (signed r route.secret (execute ~partial t route op body))
                  with Fail.E f -> signed r route.secret (store_failure t f)
                in
                try if is_data op then admitted t go else go ()
                with Answer response -> signed r route.secret response))
  with Answer response -> response

let stamped t (r : Server.request) =
  (W.receipt_header, W.receipt ~epoch:t.epoch r.received)

(* wire §2: every API answer, refusals included, carries its receipt stamp. *)
let handle t (r : Server.request) read_body =
  match Option.bind t.uploads (fun u -> Uploads.handle u r) with
    | Some response -> response
    | None -> (
        let route = route r in
        let response = answer_request t r read_body route in
        match route with
          | `Share _ | `Setup _ -> response
          | `Api -> { response with headers = stamped t r :: response.headers })

(* replication §4.9: a share written to a copy directly waits for the main. *)
let guarded composite (m : Composite.member) =
  let guard () = Composite.guard composite m "share" in
  let s = m.store in
  {
    s with
    put =
      (fun ?mode k b ->
        guard ();
        s.put ?mode k b);
    put_if_absent =
      (fun k b ->
        guard ();
        s.put_if_absent k b);
    put_if_unchanged =
      (fun k b e ->
        guard ();
        s.put_if_unchanged k b e);
    delete =
      (fun k ->
        guard ();
        s.delete k);
    delete_multi =
      (fun ks ->
        guard ();
        s.delete_multi ks);
    copy =
      (fun a b ->
        guard ();
        s.copy a b);
  }

(* §A3: a [shares] name that cannot serve links fails startup. *)
let share_member (domain : Tsync_domain.Domain.t) name =
  match Composite.share_member ~name domain.composite with
    | m, _ -> { m with store = guarded domain.composite m }
    | exception Fail.E f ->
        raise
          (Tsync_config.Config.Invalid
             (Printf.sprintf "http-proxy for %s: shares: %s"
                (Domain_name.to_string domain.name)
                f.reason))

(* frontends/http-proxy §A3, [maxEntryCommands] with [projectCommits]. *)
let projected_entry_commands = 4096

let owner_poke (d : Domain_name.t) () =
  Tsync_ipc.Ipc.advisory
    (Tsync_config.Paths.owner_socket d)
    (`Assoc
       [
         ("action", `String "poll");
         ("domain", `String (Domain_name.to_string d));
       ])

(* §4.6: a cycle that projects, asking the owner to push nothing. *)
let owner_wake (d : Domain_name.t) () =
  Tsync_ipc.Ipc.advisory
    (Tsync_config.Paths.owner_socket d)
    (`Assoc
       [
         ("action", `String "wake");
         ("domain", `String (Domain_name.to_string d));
       ])

(* §A11: with [frontend], its own entries for the route named by [domain], or
   every route; otherwise, and for [status], the full report over every route. *)
let control t stop req =
  let module P = Tsync_protocol.Protocol in
  let routes =
    match Tsync_ipc.Ipc.field req "domain" with
      | Some d when List.exists (fun r -> r.name = d) t.routes ->
          List.filter (fun r -> r.name = d) t.routes
      | _ -> t.routes
  in
  let own () : R.answer =
    {
      domains = [];
      presented = List.map (presented t) routes;
      jobs = [];
      self = self_report t t.routes;
    }
  and full arg : R.answer =
    {
      domains = fst (collect t ~arg t.routes);
      presented = [];
      jobs = [];
      self = self_report t t.routes;
    }
  in
  let answer : type a. a P.request -> a = function
    | Ping -> ()
    | Stop -> (stop () : unit)
    | Stats arg when List.mem "frontend" arg -> own ()
    | Stats arg -> full arg
    | r -> Fail.invalid "unknown action: %s" (P.action r)
  in
  let reply =
    match Tsync_ipc.Ipc.field req "action" with
      | Some "status" -> P.encode_reply (Stats []) (full ["totals"])
      | _ -> (
          match P.decode req with
            | Request r -> (
                match answer r with
                  | reply -> P.encode_reply r reply
                  | exception e -> Tsync_ipc.Ipc.failure (Fail.classify e))
            | exception e -> Tsync_ipc.Ipc.failure (Fail.classify e))
  in
  Tsync_ipc.Ipc.Reply reply

let addresses (l : Proxy_options.listener) =
  List.map
    (fun a ->
      match Unix.inet_addr_of_string a with
        | addr -> Unix.ADDR_INET (addr, l.port)
        | exception Failure _ ->
            raise
              (Tsync_config.Config.Invalid
                 (Printf.sprintf "http-proxy: bad bind address %S" a)))
    l.binds

(* §A4.6: a peer's links carry the logo set on that peer, so its store is never
   written. *)
let copy_logos bindings routes logos =
  List.iter2
    (fun ((b : Proxy_options.binding), route) logo ->
      match route.share with
        | `Member (_, m) when not (Proxy_options.is_peer b.domain m.name) ->
            Rt.spawn ~name:"share logo" (fun () ->
                Share_logo.keep_copy m.store route.domain logo)
        | _ -> ())
    (List.combine bindings routes)
    logos

let run config =
  match Proxy_options.resolve config with
    | None ->
        Log.info "http-proxy: no domain lists the frontend";
        0
    | Some (listener, bindings) -> (
        let tls =
          Option.map
            (fun (certificate, key) ->
              Tsync_http.Transport.server_tls ~certificate ~key)
            listener.tls
        in
        let logos =
          List.map
            (fun (b : Proxy_options.binding) ->
              Option.map (Share_logo.load ~domain:b.domain.name) b.share_logo)
            bindings
        in
        let routes =
          List.map2
            (fun (b : Proxy_options.binding) logo ->
              let domain =
                Tsync_domain.Domain.build ~owner:false
                  ~poke:(owner_poke b.domain.name) config b.domain
              in
              {
                name = Domain_name.to_string b.domain.name;
                domain = b.domain.name;
                secret = b.secret;
                read_only = b.read_only;
                domain_settings =
                  (* publication §4.6: nothing is projected for a read-only
                     domain. *)
                  (let project_commits =
                     b.project_commits && not b.domain.read_only
                   in
                   let stated = Tsync_config.Config.stated b.domain in
                   let local_main =
                     List.exists
                       (fun (m : Tsync_config.Config.backend) ->
                         m.role = Composite.Main && m.btype = "local")
                       b.domain.backends
                   in
                   {
                     stated with
                     entry_commands =
                       Option.value
                         ~default:
                           (if project_commits && local_main then
                              projected_entry_commands
                            else stated.entry_commands)
                         b.max_entry_commands;
                     projector =
                       (if project_commits then
                          Some (Tsync_domain.Domain.client_uuid domain)
                        else None);
                   });
                wake =
                  (if b.project_commits && not b.domain.read_only then
                     owner_wake b.domain.name
                   else ignore);
                store = Tsync_domain.Domain.store domain;
                share =
                  (match b.shares with
                    | `Off -> `Off
                    | `Self ->
                        `Self
                          (Share_server.of_context ?logo
                             (Tsync_domain.Domain.context domain))
                    | `Member name ->
                        `Member (domain.composite, share_member domain name));
              })
            bindings logos
        in
        let t =
          create ?max_concurrent:listener.max_concurrent ~listener
            ?push:
              (Option.map
                 (fun options count ->
                   Push.create ~count
                     ~dir:
                       (Filename.concat (Tsync_config.Paths.data_dir ()) "push")
                     options
                     (List.map (fun r -> r.domain) routes))
                 listener.push)
            ?uploads:
              (if
                 List.exists
                   (fun (b : Proxy_options.binding) -> b.uploads)
                   bindings
               then
                 Some
                   (fun count wrote ->
                     Uploads.create ~count ~wrote
                       ~dir:
                         (Filename.concat
                            (Tsync_config.Paths.data_dir ())
                            "uploads")
                       (List.map2
                          (fun (b : Proxy_options.binding) (r : route) ->
                            {
                              Uploads.domain = r.domain;
                              secret = r.secret;
                              read_only = r.read_only;
                              takes = b.uploads;
                              chunk = r.domain_settings.chunk;
                            })
                          bindings routes))
               else None)
            routes
        in
        let ctl =
          Tsync_ipc.Ipc.serve
            ~path:(Tsync_config.Paths.store_server_socket ())
            (control t Stop.request)
        in
        (* Lesson 8: the control socket and the listeners close on every
           path, a stop or a failure. *)
        Fun.protect ~finally:(fun () -> Tsync_ipc.Ipc.close ctl) @@ fun () ->
        match
          Server.serve ~limits:listener.limits ?tls (addresses listener)
            (handle t)
        with
          | exception e ->
              Log.err "http-proxy: cannot listen on port %d: %s" listener.port
                (Printexc.to_string e);
              1
          | server ->
              Fun.protect ~finally:(fun () -> Server.close server) @@ fun () ->
              Log.info "http-proxy: serving %s on port %d%s"
                (String.concat ", " (List.map (fun r -> r.name) routes))
                listener.port
                (if tls = None then "" else " (TLS)");
              copy_logos bindings routes logos;
              (* A burst's heap goes back to the system, as an owner's does:
                 the server runs beside one on a small host. Sites are swept
                 hourly, well within SHARE_SITE_GRACE (§A9.9). *)
              let next_sweep = ref 0. in
              (try
                 while true do
                   if Unix.gettimeofday () >= !next_sweep then (
                     sweep_sites t;
                     Option.iter Uploads.sweep t.uploads;
                     next_sweep := Unix.gettimeofday () +. 3600.);
                   Stop.sleep 60.;
                   Usage.release_if_fragmented ()
                 done
               with Stop.Stopping -> ());
              0)
