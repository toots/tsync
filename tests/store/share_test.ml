open Tsync_core
open Tsync_store
open Tsync_remote
module S = Tsync_http_proxy.Share_server
module Server = Tsync_http.Server

let p fmt = Printf.printf (fmt ^^ "\n")

let root =
  Filename.concat
    (Filename.get_temp_dir_name ())
    (Printf.sprintf "tsync-share-%d" (Unix.getpid ()))

let body_text (r : Server.response) =
  match r.body with
    | Empty -> ""
    | String s -> s
    | Bigstring b | Held { bytes = b; _ } -> Bigstring.to_string b
    | Stream { write; _ } ->
        let b = Buffer.create 64 in
        write (fun c -> Buffer.add_string b (Bigstring.to_string c));
        Buffer.contents b

let contains s sub =
  let n = String.length sub in
  let rec go i =
    i + n <= String.length s && (String.sub s i n = sub || go (i + 1))
  in
  go 0

let preview_checks () =
  let show name s =
    p "%-28s %b" name (Share_preview.valid (Bigstring.of_string s))
  in
  show "baseline 800x450" (Contract.jpeg ~w:800 ~h:450 ());
  show "progressive 450x800" (Contract.jpeg ~marker:0xC2 ~w:450 ~h:800 ());
  show "800x300" (Contract.jpeg ~w:800 ~h:300 ());
  show "800x299" (Contract.jpeg ~w:800 ~h:299 ());
  show "801x450" (Contract.jpeg ~w:801 ~h:450 ());
  show "640x480" (Contract.jpeg ~w:640 ~h:480 ());
  show "lossless frame" (Contract.jpeg ~marker:0xC3 ~w:800 ~h:450 ());
  show "arithmetic frame" (Contract.jpeg ~marker:0xC9 ~w:800 ~h:450 ());
  show "12-bit" (Contract.jpeg ~precision:12 ~w:800 ~h:450 ());
  show "over the byte cap"
    (Contract.jpeg ~pad:(Share_preview.max_bytes - 30) ~w:800 ~h:450 ());
  let ok = Contract.jpeg ~w:800 ~h:450 () in
  show "no end marker" (String.sub ok 0 (String.length ok - 2));
  show "not a JPEG" ("\x89PNG" ^ String.sub ok 4 (String.length ok - 4));
  show "segment past the end"
    (String.sub ok 0 6 ^ "\xFF\xF0" ^ String.sub ok 8 (String.length ok - 8));
  show "scan before any frame"
    ("\xFF\xD8\xFF\xDA\x00\x02" ^ String.sub ok 6 (String.length ok - 6))

(* §A9.3 through [handle], on a real store: three shared files of one domain. *)
let routes () =
  Fs.rm_rf root;
  Rt.run_sync (fun () ->
      let d = Domain_name.v "photos" in
      let main = Local.create ~name:"main" (Filename.concat root "store") in
      let composite =
        Composite.create ~domain:d
          ~data_dir:(Filename.concat root "data")
          ~owner:true ~poke:ignore
          ~knowledge:{ is_index = (fun _ -> false); is_log = (fun _ -> false) }
          [{ name = "main"; role = Main; store = main }]
      in
      let module C = struct
        let domain = d
        let store = Composite.store composite
        let composite = composite
        let versioning = false
        let chunk_size_config = Some 8
        let max_downloads = 8
        let max_chunk_buffers = 4
      end in
      let module R = Remote.Make (C) in
      let share token name content =
        (match content with
          | Some content ->
              let m =
                R.upload_chunks ~name ~size:(String.length content)
                  ~chunk_size:8
                  ~times:
                    {
                      Tsync_core.Fs.mtime = 1_000_000_000;
                      created = 1_000_000_000;
                    } (fun i ->
                    Bytes
                      (Bigstring.of_string
                         (String.sub content (i * 8)
                            (min 8 (String.length content - (i * 8))))))
              in
              R.put_manifest
                (Key.child C.domain Folder_id.root name)
                (Manifest.rename m name)
          | None -> ());
        C.store.put
          (Option.get (Key.share token))
          (Bigstring.of_string
             (Yojson.Safe.to_string
                (`Assoc
                   [
                     ("v", `Int 1);
                     ("domain", `String "photos");
                     ("type", `String "file");
                     ( "key",
                       `String (Key.to_string (Key.child d Folder_id.root name))
                     );
                     ("filename", `String name);
                     ("expires", `Int 9_999_999_999);
                   ])))
      in
      share "a1" "</script>.mp3" (Some "0123456789abcdefXYZ");
      share "a2" "notes.txt" (Some "plain words");
      share "a3" "gone.mp4" None;
      share "a4" "index.m3u8" (Some "#EXTM3U\nseg 0.ts\n");
      share "a5" "seg 0.ts" (Some "tsdata");
      share "a6" "packet.ts" (Some "Gabc");
      C.store.put
        (Option.get (Key.share "d1"))
        (Bigstring.of_string
           {|{"v":1,"domain":"photos","type":"dir","folderId":".tsync-root","filename":"all.zip","expires":9999999999}|});
      let t = S.of_context (module C) in
      let get ?accept ?(headers = []) token sub params =
        let r =
          S.handle t ~tls:false ~max_zip_members:10
            {
              Server.meth = "GET";
              target = "";
              path = "";
              query = "";
              headers =
                (headers
                @ match accept with Some a -> [("accept", a)] | None -> []);
              peer = "";
              body_length = `Length 0;
              received = 0.;
              interim = (fun _ _ -> ());
              stream_body = (fun ~limit:_ _ -> ());
            }
            ~token ~sub params
        in
        let header k = Option.value ~default:"-" (List.assoc_opt k r.headers) in
        let body = body_text r in
        let og_image =
          match String.split_on_char '"' body with
            | parts ->
                let rec find = function
                  | "og:image" :: " content=" :: url :: _ -> url
                  | _ :: rest -> find rest
                  | [] -> "-"
                in
                find parts
        in
        p "%s /%s%s%s%s -> %d%s %s | %s | %s" token sub
          (if params = [] then "" else "?json=1")
          (match accept with Some a -> " [" ^ a ^ "]" | None -> "")
          (String.concat ""
             (List.map (fun (k, v) -> Printf.sprintf " [%s: %s]" k v) headers))
          r.status
          (if header "vary" = "-" then "" else " vary " ^ header "vary")
          (header "content-type")
          (header "content-disposition")
          (if String.starts_with ~prefix:"text/html" (header "content-type")
           then
             Printf.sprintf
               "page: file mode %b, raw name %b, cache-control %s, og:image %s"
               (contains body {|"file":true|})
               (contains body "</script>.mp3")
               (header "cache-control") og_image
           else if String.starts_with ~prefix:"image/" (header "content-type")
           then
             Printf.sprintf "%d bytes, %s" (String.length body)
               (match Share_preview.dimensions body with
                 | Some (w, h) -> Printf.sprintf "JPEG %dx%d" w h
                 | None ->
                     if String.starts_with ~prefix:"\x89PNG\r\n" body then "PNG"
                     else "unknown")
           else String.trim body)
      in
      p "== routes of a file share (§A9.3)";
      get ~accept:"text/html,application/xhtml+xml,*/*;q=0.8" "a1" "" [];
      get ~accept:"image/*,*/*;q=0.8" "a1" "" [];
      get "a1" "" [];
      get "a1" "f" [];
      get "a1" "f" [("json", "1")];
      get "a1" "download" [];
      get "a1" "list" [];
      get "a2" "" [];
      get "a2" "f" [];
      get ~accept:"text/html" "a2" "" [];
      get ~accept:"text/html" "a3" "" [];
      p "== an HLS playlist and what it names, through p/ (§A9.3)";
      get ~accept:"text/html" "a4" "" [];
      get "d1" "p/index.m3u8" [];
      get "d1" "p/seg%200.ts" [];
      get "d1" "p//seg%200.ts" [];
      get "d1" "p/packet.ts" [];
      get "d1" "p/nope.ts" [];
      get "d1" "p/%2E%2E/x" [];
      get "d1" "p/%zz" [];
      get "d1" "p/%FF.ts" [];
      get "d1" "p/" [];
      get "d1" "p" [];
      get "d1" "prepare" [];
      get "d1" "progress" [];
      p "== the reserved root folder in a root share (security-model §6.3)";
      let ext = Option.get (Folder_id.of_string "0123456789ab-1") in
      let put k v = C.store.put k (Bigstring.of_string v) in
      put
        (Key.child d Folder_id.root ".tsync-ext")
        (Folder.marker_body { name = ".tsync-ext"; id = ext });
      put (Key.anchor d ext)
        (Folder.anchor_body { parent = Folder_id.root; aname = ".tsync-ext" });
      let m =
        R.upload_chunks ~name:"r1" ~size:6 ~chunk_size:8
          ~times:
            { Tsync_core.Fs.mtime = 1_000_000_000; created = 1_000_000_000 }
          (fun _ -> Bytes (Bigstring.of_string "sealed"))
      in
      R.put_manifest (Key.child d ext "r1") (Manifest.rename m "r1");
      get "d1" "list" [];
      get "d1" "p/.tsync-ext/r1" [];
      get "d1" "f" [("path", ".tsync-ext/r1")];
      get "d1" "list" [("path", ".tsync-ext")];
      let zip =
        body_text
          (S.handle t ~tls:false ~max_zip_members:10
             {
               Server.meth = "GET";
               target = "";
               path = "";
               query = "";
               headers = [];
               peer = "";
               body_length = `Length 0;
               received = 0.;
               interim = (fun _ _ -> ());
               stream_body = (fun ~limit:_ _ -> ());
             }
             ~token:"d1" ~sub:"download" [])
      in
      p "zip names notes.txt %b, .tsync-ext %b" (contains zip "notes.txt")
        (contains zip ".tsync-ext");
      p "== link previews (§A9.3, §A9.6, §A9.8)";
      let whatsapp = [("user-agent", "WhatsApp/2.24.1.6 A")] in
      get ~accept:"*/*" ~headers:whatsapp "a1" "" [];
      get ~headers:[("user-agent", "curl/8.0")] "a1" "" [];
      get ~accept:"text/html" ~headers:[("host", "box.lan:8080")] "a1" "" [];
      get ~accept:"text/html"
        ~headers:
          [
            ("host", "127.0.0.1:5446");
            ("x-forwarded-proto", "https");
            ("x-forwarded-host", "files.example, edge.example");
          ]
        "a1" "" [];
      get ~headers:whatsapp "a2" "" [];
      get "a1" "preview" [];
      get "a2" "preview" [];
      get "a3" "preview" [];
      get "ffff" "preview" [];
      let store token s =
        C.store.put
          (Option.get (Key.share_preview C.domain token))
          (Bigstring.of_string s)
      in
      store "a1" (Contract.jpeg ~w:800 ~h:450 ());
      store "a2" (Contract.jpeg ~w:640 ~h:480 ());
      get "a1" "preview" [];
      get "a2" "preview" [];
      store "a2" (Contract.jpeg ~w:800 ~h:450 ());
      get "a2" "preview" []);
  Fs.rm_rf root

let () =
  p "== ranges of a 39-byte file (§A9.5)";
  List.iter
    (fun h ->
      p "%-16s %s"
        (Option.value ~default:"(none)" h)
        (match S.parse_range 39 h with
          | `Whole -> "whole"
          | `Unsatisfiable -> "416"
          | `Range (a, b) -> Printf.sprintf "bytes %d-%d/39" a b))
    [
      None;
      Some "bytes=6-10";
      Some "bytes=6-";
      Some "bytes=-5";
      Some "bytes=-100";
      Some "bytes=30-100";
      Some "bytes=39-";
      Some "bytes=10-6";
      Some "bytes=1-2,4-5";
      Some "bytes=+1-2";
      Some "items=1-2";
      Some "bytes=-0";
    ];
  p "== content-disposition (security §13)";
  p "%s" (S.disposition "attachment" "report.pdf");
  p "%s" (S.disposition "inline" "a\"b\\c ✓\n.txt");
  p "== files that open the viewer page (§A9.3)";
  List.iter
    (fun name -> p "%-12s %b" name (S.media name))
    [
      "a.MP3";
      "a.mp4";
      "a.jpg";
      "a.pdf";
      "a.URL";
      "a.webloc";
      "a.desktop";
      "a.m3u8";
      "a.txt";
      "a.html";
      "a.json";
      "a.bin";
      "mp3";
    ];
  p "== served types (§A9.5)";
  let packet = "G" ^ String.make 187 'x' in
  List.iter
    (fun (name, content) ->
      let size = String.length content in
      p "%-10s %4d bytes  %s" name size
        (Option.value ~default:"-"
           (Mime.served ~size
              ~head:(fun n -> String.sub content 0 (min n size))
              name)))
    [
      ("seg.ts", packet ^ packet ^ packet);
      ("short.ts", "Gabc");
      ("app.ts", packet ^ "x");
      ("empty.ts", "");
      ("a.TS", packet);
      ("a.mp4", "xyz");
      ("a.bin", "G");
    ];
  p "== preview image check (§A9.8)";
  preview_checks ();
  routes ();
  p "== single-pass templating";
  p "%s" (S.fill "<h1>__A__</h1> __B__" [("__A__", "__B__"); ("__B__", "b")]);
  p "== JSON inside a script";
  p "%s"
    (S.script_json (`Assoc [("title", `String "</script><b>&\xe2\x80\xa8")]))
