(* backends/http-proxy §3.5: the answer signature's vector, and what it
   binds. *)
open Tsync_core
module W = Tsync_http_proxy_client.Proxy_wire

let p fmt = Printf.printf (fmt ^^ "\n")
let bs = Bigstring.of_string
let secret = "s3cret"

let request =
  W.signature ~secret ~meth:"GET" ~target:"/domains" ~timestamp:"1727600000"
    Bigstring.empty

let body = {|{"domains":[]}|}

let () =
  p "== vector";
  p "request   %s" request;
  p "body hash %s" (W.body_hash (bs body));
  let good =
    W.answer_signature ~secret ~request ~status:200 ~headers:[]
      (W.body_hash (bs body))
  in
  p "signature %s" good;
  p "== what it binds";
  let check label ?(secret = secret) ?(request = request) ?(status = 200)
      ?(headers = []) ?(signature = Some good) ?(body = body) () =
    let headers =
      headers
      @ Option.fold ~none:[]
          ~some:(fun s -> [(W.answer_signature_header, s)])
          signature
    in
    p "%-34s %b" label
      (W.answer_verifies ~secret ~request ~status ~headers (bs body))
  in
  check "as signed" ();
  check "wrong secret" ~secret:"other" ();
  check "another request" ~request:(String.make 64 '0') ();
  check "another status" ~status:404 ();
  check "another body" ~body:{|{"domains":[1]}|} ();
  check "an added x-tsync- header" ~headers:[("x-tsync-size", "3")] ();
  check "x-tsync-received added" ~headers:[(W.receipt_header, "ab:1")] ();
  check "another header added" ~headers:[("content-type", "text/plain")] ();
  check "upper-case hex" ~signature:(Some (String.uppercase_ascii good)) ();
  check "no signature" ~signature:None ();
  p "== headers";
  let headers = [("x-tsync-size", "3"); ("x-tsync-etag", "e")] in
  let signed headers =
    W.answer_signature ~secret ~request ~status:200 ~headers
      (W.body_hash Bigstring.empty)
  in
  p "%-34s %b" "order does not matter"
    (signed headers = signed (List.rev headers));
  p "%-34s %b" "a value does"
    (signed headers <> signed [("x-tsync-size", "4"); ("x-tsync-etag", "e")]);
  let by_name =
    Digestif.SHA256.(
      to_hex
        (hmac_string ~key:secret
           (String.concat "\n"
              [
                "ANSWER";
                request;
                "200";
                to_hex (digest_string "x-tsync-size:1\nx-tsync-size-hint:2\n");
                W.body_hash Bigstring.empty;
              ])))
  in
  p "%-34s %b" "a name before the one it prefixes"
    (signed [("x-tsync-size-hint", "2"); ("x-tsync-size", "1")] = by_name);
  p "== a body in pieces";
  p "%-34s %b" "hashes as the whole"
    (W.pieces_hash (fun write ->
         write (bs "{\"domains\"");
         write (bs ":[]}"))
    = W.body_hash (bs body))
