(* backends/http-proxy §3.5: a client over plain http against a server that
   signs its answers, one that does not, and answers changed on the way. *)
open Tsync_core
open Tsync_store
open Tsync_http
module P = Tsync_http_proxy.Store_server
module W = Tsync_http_proxy_client.Proxy_wire

let p fmt = Printf.printf (fmt ^^ "\n%!")
let secret = String.make 40 's'
let ro_secret = String.make 40 'r'
let bs = Bigstring.of_string

let kind f =
  match f () with
    | _ -> "ok"
    | exception Fail.E fl -> Fail.kind_name fl.kind
    | exception e -> Printexc.to_string e

let route ?(read_only = false) ~secret name store =
  {
    P.name;
    domain = Domain_name.v name;
    secret;
    read_only;
    domain_settings =
      {
        chunk = 4096;
        symlinks = `Skip;
        lease = 20.;
        quarantine = 200.;
        settle = 420.;
        entry_commands = 64;
        projector = None;
        extensions = [];
        vault_lock = Vault_lock.none;
      };
    store;
    share = `Off;
    wake = ignore;
  }

let () =
  let root =
    Filename.concat
      (Filename.get_temp_dir_name ())
      (Printf.sprintf "tsync-proxy-unsigned-%d" (Unix.getpid ()))
  in
  Fs.rm_rf root;
  Rt.run_sync (fun () ->
      let local name = Local.create ~name (Filename.concat root name) in
      let proxy =
        P.create ~max_concurrent:4
          [
            route ~secret "d" (local "d");
            route ~secret:ro_secret ~read_only:true "ro" (local "ro");
          ]
      in
      let altered b = bs (String.make (Bigstring.length b) 'x') in
      let on_the_way = ref `Untouched in
      let requests = ref 0 in
      let server =
        Server.serve
          [Unix.ADDR_INET (Unix.inet_addr_loopback, 0)]
          (fun r read_body ->
            incr requests;
            let answer = P.handle proxy r read_body in
            let without name =
              List.filter (fun (k, _) -> k <> name) answer.headers
            in
            match !on_the_way with
              | `Untouched -> answer
              | `Unsigned ->
                  { answer with headers = without W.answer_signature_header }
              | `Body -> (
                  match answer.body with
                    | Bigstring b ->
                        { answer with body = Bigstring (altered b) }
                    | Held h ->
                        {
                          answer with
                          body = Held { h with bytes = altered h.bytes };
                        }
                    | _ -> answer)
              | `Size ->
                  if List.mem_assoc "x-tsync-size" answer.headers then
                    {
                      answer with
                      headers = ("x-tsync-size", "1") :: without "x-tsync-size";
                    }
                  else answer)
      in
      let url =
        match Server.addresses server with
          | [ADDR_INET (_, port)] -> Printf.sprintf "http://127.0.0.1:%d" port
          | _ -> assert false
      in
      let client ?(secret = secret) domain =
        (Option.get (Driver.find "http-proxy")).create ~admission:Uplink.none
          ~domain:(Domain_name.v domain) ~name:("proxy-" ^ domain)
          [("url", Field_spec.S url); ("secret", Field_spec.S secret)]
      in
      let s = client "d" and ro = client ~secret:ro_secret "ro" in
      let held = Key.v "tsync/d/held" and absent = Key.v "tsync/d/absent" in
      let get k = Option.map Bigstring.to_string (s.get_opt k) in
      let costing f =
        let before = !requests in
        let v = f () in
        Printf.sprintf "%s in %d request(s)" v (!requests - before)
      in
      p "== a server that signs";
      s.put held (bs "body");
      p "  get: %s" (Option.value ~default:"none" (get held));
      p "  get of an absent key: %s" (Option.value ~default:"none" (get absent));
      p "  head: %s"
        (Option.fold ~none:"none"
           ~some:(fun (e : Store.entry) -> string_of_int e.size)
           (s.head_opt held));
      p "  listing, streamed: %d entries"
        (List.length (s.list_prefix (Key.domain_prefix (Domain_name.v "d"))));
      p "  read-only put: %s"
        (kind (fun () -> ro.put (Key.v "tsync/ro/x") (bs "x")));
      p "== signatures removed on the way";
      on_the_way := `Unsigned;
      p "  get: %s" (costing (fun () -> kind (fun () -> get held)));
      p "  get of an absent key: %s"
        (costing (fun () -> kind (fun () -> get absent)));
      p "  head: %s" (costing (fun () -> kind (fun () -> s.head_opt held)));
      p "  listing: %s"
        (kind (fun () -> s.list_prefix (Key.domain_prefix (Domain_name.v "d"))));
      p "  read-only put: %s"
        (kind (fun () -> ro.put (Key.v "tsync/ro/x") (bs "x")));
      p "== a body changed on the way";
      on_the_way := `Body;
      p "  get: %s" (kind (fun () -> get held));
      p "== a header changed on the way";
      on_the_way := `Size;
      p "  head: %s" (kind (fun () -> s.head_opt held));
      p "== asked or not";
      on_the_way := `Untouched;
      let raw headers =
        let target = "/domains" in
        let r =
          Client.request (Client.endpoint url) ~meth:"GET"
            ~headers:(fun () ->
              headers @ W.sign ~secret ~meth:"GET" ~target Bigstring.empty)
            target
        in
        Printf.sprintf "HTTP %d, signed %b" r.status
          (List.mem_assoc W.answer_signature_header r.headers)
      in
      p "  a request that asks: %s" (raw [(W.answer_header, "signed")]);
      p "  a request that does not: %s" (raw []);
      Server.close server);
  Fs.rm_rf root
