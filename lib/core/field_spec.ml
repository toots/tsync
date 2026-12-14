type kind = String | Bool | Bool_or_string | Int | Size | Path | List | Float

type field = {
  name : string;
  label : string;
  kind : kind;
  default : string option;
  secret : bool;
  required : bool;
  check : string -> string option;
  blank : string option;
}

let f ?(secret = false) ?(required = false) ?default ?(check = fun _ -> None)
    ?blank name label kind =
  { name; label; kind; default; secret; required; check; blank }

type value =
  | S of string
  | B of bool
  | I of int
  | F of float
  | L of string list

let all_of chars s = s <> "" && String.for_all (String.contains chars) s

(* The first two octets of a dotted quad as every resolver reads it: a leading
   zero would make the part octal for some of them. *)
let octets host =
  let parts = String.split_on_char '.' host in
  let plain part =
    all_of "0123456789" part && (part = "0" || part.[0] <> '0')
  in
  match List.map int_of_string_opt parts with
    | [Some a; Some b; Some c; Some d]
      when List.for_all plain parts
           && List.for_all (fun octet -> octet <= 255) [a; b; c; d] ->
        Some (a, b)
    | _ -> None

let is_loopback host =
  host = "localhost" || host = "::1" || host = "[::1]"
  || match octets host with Some (127, _) -> true | _ -> false

let host_of_url url =
  let rest =
    match String.index_opt url ':' with
      | Some i when i + 3 <= String.length url ->
          String.sub url (i + 3) (String.length url - i - 3)
      | _ -> url
  in
  let hostport =
    match String.index_opt rest '/' with
      | Some i -> String.sub rest 0 i
      | None -> rest
  in
  if String.starts_with ~prefix:"[" hostport then (
    match String.index_opt hostport ']' with
      | Some i -> String.sub hostport 0 (i + 1)
      | None -> hostport)
  else (
    match String.rindex_opt hostport ':' with
      | Some i -> String.sub hostport 0 i
      | None -> hostport)

(* The first group of an IPv6 literal, in its brackets or bare: no name holds a
   colon. *)
let ipv6_prefix host =
  let n = String.length host in
  let host =
    if n >= 2 && host.[0] = '[' && host.[n - 1] = ']' then
      String.sub host 1 (n - 2)
    else host
  in
  match String.split_on_char ':' host with
    | group :: _ :: _
      when all_of "0123456789abcdef" group && String.length group <= 4 ->
        int_of_string_opt ("0x" ^ group)
    | _ -> None

(* security §9: decided from the text, so no resolver answer can widen it. *)
let is_local_network host =
  let host = String.lowercase_ascii host in
  match (octets host, ipv6_prefix host) with
    | Some (a, b), _ ->
        a = 10
        || (a = 172 && b >= 16 && b <= 31)
        || (a = 192 && b = 168)
        || (a = 169 && b = 254)
    | None, Some group ->
        group land 0xfe00 = 0xfc00 || group land 0xffc0 = 0xfe80
    | None, None ->
        String.length host > 6
        && String.ends_with ~suffix:".local" host
        && all_of "abcdefghijklmnopqrstuvwxyz0123456789-." host

let cleartext_allowed ~local_network host =
  is_loopback host || (local_network && is_local_network host)

let http_url ?(bare_host = false) ?(local_network = false) url =
  if String.starts_with ~prefix:"http://" url then
    if cleartext_allowed ~local_network (host_of_url url) then None
    else if local_network then
      Some
        "plain http is refused for a host that is neither a loopback address \
         nor on the local network (a .local name or a private address)"
    else Some "plain http is refused for a host that is not a loopback address"
  else if String.starts_with ~prefix:"https://" url || bare_host then None
  else Some "expected an http(s) URL"

let min_secret_length = 32

let secret_length s =
  if String.length s < min_secret_length then
    Some (Printf.sprintf "must have at least %d characters" min_secret_length)
  else None

let absolute_path p =
  if not (Filename.is_relative p) then None else Some "must be an absolute path"

let absolute_or_home p =
  if (not (Filename.is_relative p)) || String.starts_with ~prefix:"~/" p then
    None
  else Some "must be absolute or start with ~/"
