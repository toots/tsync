open Tsync_core
open Tsync_config
module L = Setup_link

type error = Refused of string | Failed of string

exception Stop of error

let refuse fmt = Printf.ksprintf (fun m -> raise (Stop (Refused m))) fmt
let fail fmt = Printf.ksprintf (fun m -> raise (Stop (Failed m))) fmt

let field name (b : Config.backend) =
  match List.assoc_opt name b.fields with Some (S s) -> Some s | _ -> None

let trim_slash u =
  if String.ends_with ~suffix:"/" u then String.sub u 0 (String.length u - 1)
  else u

let proxy_store name (b : L.backend) =
  (Option.get (Tsync_store.Driver.find "http-proxy")).create ~domain:name
    ~admission:Tsync_store.Uplink.none ~name:b.name
    [("url", S b.url); ("secret", S b.secret)]

let check_served name (b : L.backend) =
  ignore ((proxy_store name b).head_opt (Key.cursor name))

(* §5.1 step 2. *)
let shared_backend ~served ~url (d : Config.domain) =
  let name = Domain_name.to_string d.name in
  match served d with
    | Some secret -> (
        match url with
          | Some url -> { L.name = "server"; url = trim_slash url; secret }
          | None ->
              refuse
                "%s is served by this machine; give the address clients reach \
                 it at with --url"
                name)
    | None -> (
        let proxy role (b : Config.backend) =
          b.btype = "http-proxy" && b.role = role
        in
        match
          List.find_map
            (fun role -> List.find_opt (proxy role) d.backends)
            [Main; Replica; Read_only]
        with
          | Some b -> (
              match (field "url" b, field "secret" b) with
                | Some url, Some secret ->
                    { L.name = b.bname; url = trim_slash url; secret }
                | _ ->
                    refuse "%s: its %s backend has no url or secret" name
                      b.bname)
          | None ->
              refuse
                "%s is neither served by this machine nor reached through a \
                 tsync server"
                name)

(* §4: the extensions a joining machine follows are those its server states. *)
let describe ~look (d : Config.domain) backend =
  let stated =
    ((proxy_store d.name backend).capabilities (Key.domain_prefix d.name))
      .domain_settings
  in
  let extensions =
    Config.extensions_in_force { d with extensions = None } stated
  in
  let vault = if extensions = [] then None else look d in
  { L.name = d.name; extensions; vault }

let write_manifest (first : Config.domain) first_backend (link : L.link) stored
    =
  let store = proxy_store first.name first_backend in
  let key = Option.get (Key.share link.token) in
  (match
     store.put_if_absent key (Bigstring.of_string (L.stored_to_string stored))
   with
    | Won -> ()
    | Held _ -> fail "the generated token is taken; try again");
  (* §5.1: a server that stores the manifest but has no /join/ is one that
     predates setup links. *)
    match L.fetch link with
    | Ok _ -> ()
    | Error _ ->
        ignore (store.delete key);
        fail "%s is too old to hold setup links" first_backend.url

let make ~served ~look ?url ~expires (config : Config.t) domains =
  try
    if List.length domains > L.max_domains then
      refuse "a setup link holds at most %d domains" L.max_domains;
    if url <> None && not (List.exists (fun d -> served d <> None) domains) then
      refuse "--url is for a domain this machine serves, and none of these is";
    let shared =
      List.map (fun d -> (d, shared_backend ~served ~url d)) domains
    in
    List.iter (fun ((d : Config.domain), b) -> check_served d.name b) shared;
    let about = List.map (fun (d, b) -> describe ~look d b) shared in
    let first, first_backend = List.hd shared in
    let link, stored =
      L.create ~base:first_backend.url ~expires ~from:config.client_name ~about
        (List.map
           (fun ((d : Config.domain), b) -> { L.name = d.name; backends = [b] })
           shared)
    in
    write_manifest first first_backend link stored;
    Ok (link, stored)
  with
    | Stop e -> Error e
    | Fail.E f -> Error (Failed f.reason)
