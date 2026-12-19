open Tsync_config

type sites = { root : string; url : string }

type listener = {
  port : int;
  binds : string list;
  tls : (string * string) option;
  max_concurrent : int option;
  max_put_body : int;
  max_bulk_body : int;
  max_body_memory : int;
  max_share_responses : int;
  max_zip_members : int;
  sites : sites option;
  push : Push.options option;  (** the four [push_*] options (§A4.7) *)
  limits : Tsync_http.Server.limits;
}

type binding = {
  domain : Config.domain;
  secret : string;
  shares : [ `Off | `Self | `Member of string ];
  share_logo : string option;
  read_only : bool;
  uploads : bool;
  project_commits : bool;
  max_entry_commands : int option;
}

let invalid fmt = Printf.ksprintf (fun m -> raise (Config.Invalid m)) fmt
let mib = 1024 * 1024

let present (o : Config.value option) =
  match o with Some (S "") | None -> None | v -> v

(* A listener option is set at most once across bindings. *)
let listener_value bindings name =
  match
    List.sort_uniq compare
      (List.filter_map
         (fun opts -> present (List.assoc_opt name opts))
         bindings)
  with
    | [] -> None
    | [v] -> Some v
    | _ ->
        invalid "http-proxy: %s differs between domains; the listener is shared"
          name

(* An unset secret inherits the value every binding that sets one agrees on;
   exposure (shares, readOnly) never crosses domains. *)
let inherited bindings opts name =
  match present (List.assoc_opt name opts) with
    | Some v -> Some v
    | None -> (
        match
          List.sort_uniq compare
            (List.filter_map
               (fun o -> present (List.assoc_opt name o))
               bindings)
        with
          | [v] -> Some v
          | _ -> None)

let int = function Some (Config.I n) -> Some n | _ -> None
let str = function Some (Config.S s) -> Some s | _ -> None

let float = function
  | Some (Config.F f) -> Some f
  | Some (Config.I n) -> Some (float_of_int n)
  | _ -> None

let bool = function Some (Config.B b) -> b | _ -> false

let positive name = function
  | Some n when n <= 0 -> invalid "http-proxy: %s must be positive" name
  | v -> v

let sites_url u =
  if String.contains u '?' || String.contains u '#' then
    invalid "http-proxy: sites_url takes no query or fragment";
  if String.ends_with ~suffix:"/" u then String.sub u 0 (String.length u - 1)
  else u

let is_peer (d : Config.domain) name =
  List.exists
    (fun (b : Config.backend) -> b.bname = name && b.btype = "http-proxy")
    d.backends

let share_logo dom shares opts =
  let invalid why =
    invalid "http-proxy for %s: shareLogo %s"
      (Tsync_core.Domain_name.to_string dom.Config.name)
      why
  in
  match (str (present (List.assoc_opt "shareLogo" opts)), shares) with
    | None, _ -> None
    | Some _, `Off -> invalid "needs shares"
    | Some _, `Member m when is_peer dom m ->
        invalid (Printf.sprintf "is set on the server behind %s, not here" m)
    | path, _ -> path

let resolve (config : Config.t) =
  let bound =
    List.filter_map
      (fun (d : Config.domain) ->
        Option.map
          (fun (f : Config.frontend) -> (d, f.options))
          (Config.frontend d "http-proxy"))
      config.domains
  in
  if bound = [] then None
  else (
    let all = List.map snd bound in
    let lv name = listener_value all name in
    let tls =
      match (str (lv "ssl_certificate"), str (lv "ssl_certificate_key")) with
        | Some c, Some k -> Some (c, k)
        | None, None -> None
        | _ ->
            invalid
              "http-proxy: ssl_certificate and ssl_certificate_key go together"
    in
    let binds =
      match str (lv "bind") with
        | Some b ->
            List.filter (( <> ) "")
              (List.map String.trim (String.split_on_char ',' b))
        | None -> if tls = None then ["127.0.0.1"; "::1"] else ["0.0.0.0"; "::"]
    in
    let size name default =
      Option.value ~default (positive name (int (lv name)))
    in
    let d = Tsync_http.Server.default_limits in
    let secs name default = Option.value ~default (float (lv name)) in
    let listener =
      {
        port =
          Option.value
            ~default:(if tls = None then 80 else 443)
            (int (lv "port"));
        binds;
        tls;
        max_concurrent = positive "max_concurrent" (int (lv "max_concurrent"));
        max_put_body = size "max_put_body" (256 * mib);
        max_bulk_body = size "max_bulk_body" mib;
        max_body_memory = size "max_body_memory" (1024 * mib);
        max_share_responses = size "max_share_responses" 64;
        max_zip_members = size "max_zip_members" 100_000;
        sites =
          (match (str (lv "sites_root"), str (lv "sites_url")) with
            | Some root, Some url -> Some { root; url = sites_url url }
            | None, None -> None
            | _ -> invalid "http-proxy: sites_root and sites_url go together");
        push =
          (match
             ( str (lv "push_key"),
               str (lv "push_key_id"),
               str (lv "push_team_id"),
               str (lv "push_topic") )
           with
            | Some key, Some key_id, Some team_id, Some topic ->
                Some { Push.key; key_id; team_id; topic }
            | None, None, None, None -> None
            | _ ->
                invalid
                  "http-proxy: push_key, push_key_id, push_team_id and \
                   push_topic go together");
        limits =
          {
            d with
            header_timeout = secs "header_timeout" d.header_timeout;
            idle_timeout = secs "idle_timeout" d.idle_timeout;
            keepalive_timeout = secs "keepalive_timeout" d.keepalive_timeout;
            max_connections = size "max_connections" d.max_connections;
          };
      }
    in
    let bindings =
      List.map
        (fun ((dom : Config.domain), opts) ->
          let name = Tsync_core.Domain_name.to_string dom.name in
          let secret =
            match str (inherited all opts "secret") with
              | Some s -> s
              | None -> invalid "http-proxy for %s: a secret is required" name
          in
          let shares =
            match Config.share_member_name dom with
              | Some m -> `Member m
              | None ->
                  if bool (present (List.assoc_opt "shares" opts)) then `Self
                  else `Off
          in
          {
            domain = dom;
            secret;
            shares;
            share_logo = share_logo dom shares opts;
            read_only =
              dom.read_only || bool (present (List.assoc_opt "readOnly" opts));
            uploads = bool (present (List.assoc_opt "uploads" opts));
            project_commits =
              (match present (List.assoc_opt "projectCommits" opts) with
                | None -> true
                | Some (Config.B b) -> b
                | Some _ ->
                    invalid
                      "http-proxy for %s: projectCommits must be a boolean" name);
            max_entry_commands =
              (match present (List.assoc_opt "maxEntryCommands" opts) with
                | Some (Config.I n) when n >= 1 -> Some n
                | None -> None
                | Some _ ->
                    invalid
                      "http-proxy for %s: maxEntryCommands must be 1 or more"
                      name);
          })
        bound
    in
    Some (listener, bindings))
