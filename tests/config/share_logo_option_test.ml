(* The [shareLogo] option (spec http-proxy §A3): where it may be set, and the
   files it refuses. *)

open Tsync_core
open Tsync_config
module O = Tsync_http_proxy.Proxy_options
module Logo = Tsync_http_proxy.Share_logo

let p fmt = Printf.printf (fmt ^^ "\n")

let domain name ~main options =
  Printf.sprintf
    {|{"name":"%s","versioning":true,"extensions":[],"backends":[%s],"frontends":[{"type":"http-proxy","secret":"0123456789abcdef0123456789abcdef"%s}]}|}
    name main options

let disk = {|{"type":"local","name":"disk","role":"main","path":"/srv/d"}|}

let peer =
  {|{"type":"http-proxy","name":"server","role":"main","url":"https://peer.example","secret":"0123456789abcdef0123456789abcdef"}|}

let resolved what domains =
  match
    O.resolve
      (Config.of_string
         (Printf.sprintf {|{"name":"laptop","domains":[%s]}|}
            (String.concat "," domains)))
  with
    | exception Config.Invalid e -> p "%s: refused: %s" what e
    | None -> failwith "a binding expected"
    | Some (_, bindings) ->
        p "%s: %s" what
          (String.concat ", "
             (List.map
                (fun (b : O.binding) ->
                  Domain_name.to_string b.domain.name
                  ^ "="
                  ^ Option.value ~default:"none" b.share_logo)
                bindings))

let png =
  "\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR\x00\x00\x03\x20\x00\x00\x01\xa4"

let load what contents =
  let path = Filename.temp_file "tsync-logo" ".png" in
  (match contents with
    | Some c -> Fs.write_file_for_test path c
    | None -> Sys.remove path);
  (match Logo.load ~domain:(Domain_name.v "Files") path with
    | b -> p "%s: %d bytes" what (String.length b)
    | exception Config.Invalid e ->
        p "%s: refused: %s" what (Text.replace_all ~sub:path ~by:"<path>" e));
  if contents <> None then Sys.remove path

let () =
  let logo = {|,"shareLogo":"/srv/logo.png"|} in
  p "== where it is set";
  resolved "shares on, and a domain beside it"
    [
      domain "A" ~main:disk ({|,"shares":true|} ^ logo);
      domain "B" ~main:disk {|,"shares":true|};
    ];
  resolved "links of a member"
    [domain "A" ~main:disk ({|,"shares":"disk"|} ^ logo)];
  resolved "links of another server"
    [domain "A" ~main:peer ({|,"shares":"server"|} ^ logo)];
  resolved "shares off" [domain "A" ~main:disk logo];
  resolved "a relative path"
    [domain "A" ~main:disk {|,"shares":true,"shareLogo":"logo.png"|}];
  p "== the file";
  let padded n = Some (png ^ String.make (n - String.length png) 'x') in
  load "a PNG" (Some png);
  load "at the limit" (padded Logo.max_bytes);
  load "over the limit" (padded (Logo.max_bytes + 1));
  load "a JPEG" (Some "\xff\xd8\xff\xe0 and then some more bytes");
  load "cut short" (Some (String.sub png 0 20));
  load "no width" (Some (String.sub png 0 16 ^ String.make 8 '\000'));
  load "missing" None
