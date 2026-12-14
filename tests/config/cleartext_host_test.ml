(* security §9: which hosts a URL may name in plain http, with and without the
   local-network exception of the http-proxy backend. *)
open Tsync_core

let verdict = function None -> "accepted" | Some _ -> "refused"

let () =
  List.iter
    (fun url ->
      Printf.printf "%-40s %-9s with the exception: %s\n" url
        (verdict (Field_spec.http_url url))
        (verdict (Field_spec.http_url ~local_network:true url)))
    [
      "https://nas.example.org";
      "http://localhost:8080";
      "http://127.0.0.1:8080";
      "http://[::1]:8080";
      "http://chrissy.local:5446";
      "http://Chrissy.LOCAL";
      "http://10.0.0.7";
      "http://172.16.0.1:80";
      "http://172.31.255.255";
      "http://192.168.68.54:5446/base";
      "http://169.254.10.1";
      "http://[fd12:3456::1]:5446";
      "http://[fe80::1]";
      "http://nas.lan:8080";
      "http://nas.example.org";
      "http://8.8.8.8";
      "http://172.32.0.1";
      "http://172.15.0.1";
      "http://192.169.0.1";
      "http://[2001:db8::1]";
      "http://[fec0::1]";
      "http://10.0.0.1.example.org";
      "http://192.168.1.1.nip.io";
      "http://local";
      "http://.local";
      "http://evil.example#.local";
      "http://evil.example?x=.local";
      "http://chrissy.local@evil.example";
      "http://0x0a.0.0.1";
      "http://1_0.0.0.1";
      "http://10.0.0.256";
      "http://10.0.1";
      "http://010.0.0.1";
      "http://0172.016.0.1";
      "http://0127.0.0.1";
      "http://127.0.0.1.example.org";
      "http://127.1";
      "HTTP://192.168.1.20:8080";
    ]
