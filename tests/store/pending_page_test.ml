(* Pending shares on a listener (spec http-proxy §A9.10). *)

open Tsync_core
open Tsync_store
module S = Tsync_http_proxy.Share_server
module Server = Tsync_http.Server

let p fmt = Printf.printf (fmt ^^ "\n")
let d = Domain_name.v "d"

let root =
  Filename.concat
    (Filename.get_temp_dir_name ())
    (Printf.sprintf "tsync-pending-page-%d" (Unix.getpid ()))

let request accept =
  {
    Server.meth = "GET";
    target = "";
    path = "";
    query = "";
    headers = [("accept", accept)];
    peer = "";
    body_length = `Length 0;
    received = 0.;
    interim = (fun _ _ -> ());
    stream_body = (fun ~limit:_ _ -> ());
  }

let shown (r : Server.response) =
  let header k = Option.value ~default:"-" (List.assoc_opt k r.headers) in
  let text =
    match r.body with
      | String s when String.starts_with ~prefix:"<!doctype" s ->
          let has what =
            if Text.contains s (Printf.sprintf {|"%s":true|} what) then
              " " ^ what
            else ""
          in
          "page:" ^ has "file" ^ has "pending" ^ has "waiting"
      | String s when String.starts_with ~prefix:"\x89PNG" s -> "(an image)"
      | String s -> String.trim s
      | Empty -> "(empty)"
      | Bigstring _ | Held _ | Stream _ -> "(bytes)"
  in
  Printf.sprintf "%d, cache-control %s, retry-after %s: %s" r.status
    (header "cache-control") (header "retry-after") text

let () =
  Fs.rm_rf root;
  Rt.run_sync (fun () ->
      let store = Local.create ~name:"main" (Filename.concat root "store") in
      let composite =
        Composite.create ~domain:d
          ~data_dir:(Filename.concat root "data")
          ~owner:true ~poke:ignore
          ~knowledge:
            { Composite.is_index = Fun.const false; is_log = Fun.const false }
          [{ name = "main"; role = Main; store }]
      in
      let t =
        S.of_context
          (module struct
            let domain = d
            let store = Composite.store composite
            let composite = composite
            let versioning = false
            let chunk_size_config = None
            let max_downloads = 1
            let max_chunk_buffers = 4
          end)
      in
      let put k b = store.put k (Bigstring.of_string b) in
      put (Key.chunk d (Chunk_key.of_body "x")) "x";
      let docs = Folder_id.v "0000000000a1-1" in
      let file parent name =
        put (Key.child d parent name)
          (Manifest.make ~name ~size:Chunking.chunk_size_min
             ~times:{ Tsync_core.Fs.mtime = 0; created = 0 }
             ~chunk_size:Chunking.chunk_size_min
             [Chunk_key.of_body "x"])
            .body
      in
      let share token what ~pending =
        put
          (Option.get (Key.share token))
          (Printf.sprintf
             {|{"v":1,"domain":"d","expires":9999999999,%s,"pending":%b}|} what
             pending)
      in
      let site_options =
        {
          Tsync_http_proxy.Proxy_options.root = Filename.concat root "sites";
          url = "https://sites.example";
        }
      in
      let made = ref 0 in
      Atomic.set Share_preview.thumbnailer
        (Some
           (fun ~kind:_ ~deadline:_ _ ->
             incr made;
             None));
      let get ?(accept = "*/*") ?(sites = false) token sub params =
        p "  %s%s%s: %s" token
          (if sub = "" then "" else "/" ^ sub)
          (if accept = "*/*" then "" else ", a browser")
          (shown
             (S.handle t
                ?sites:(if sites then Some site_options else None)
                ~self:"http://self.example" ~tls:false ~max_zip_members:10
                ~token ~sub (request accept) params))
      in
      let html = "text/html" in
      let a = Key.to_string (Key.child d Folder_id.root "a.txt") in
      let a_file =
        Printf.sprintf {|"type":"file","key":"%s","filename":"a.txt"|} a
      in
      let folder =
        {|"type":"dir","folderId":"0000000000a1-1","filename":"docs.zip"|}
      in
      share "f1" a_file ~pending:true;
      p "== a file not there";
      get ~accept:html "f1" "" [];
      List.iter (fun sub -> get "f1" sub []) [""; "download"; "f"; "state"];
      file Folder_id.root "a.txt";
      p "== an older version there";
      get ~accept:html "f1" "" [];
      get "f1" "f" [("json", "1")];
      p "== ready";
      share "f1" a_file ~pending:false;
      List.iter (fun sub -> get "f1" sub [("json", "1")]) ["f"; "state"];
      p "== a picture's preview, an older version there";
      let picture ~pending =
        share "b1" ~pending
          (Printf.sprintf {|"type":"file","key":"%s","filename":"p.jpg"|}
             (Key.to_string (Key.child d Folder_id.root "p.jpg")))
      in
      file Folder_id.root "p.jpg";
      picture ~pending:true;
      get "b1" "preview" [];
      p "  images asked for: %d" !made;
      picture ~pending:false;
      get "b1" "preview" [];
      p "  images asked for once ready: %d" !made;
      p "== a folder not there";
      share "d1" folder ~pending:true;
      get ~accept:html "d1" "" [];
      List.iter (fun sub -> get "d1" sub []) ["list"; "prepare"; "preview"];
      p "== a folder partly there";
      put (Key.anchor d docs)
        (Folder.anchor_body { parent = Folder_id.root; aname = "docs" });
      file docs "b.txt";
      get ~accept:html "d1" "" [];
      List.iter
        (fun sub -> get "d1" sub [])
        ["list"; "p/c.txt"; "download"; "prepare"; "progress"; "state"];
      get "d1" "f" [("path", "b.txt"); ("json", "1")];
      p "== ready";
      share "d1" folder ~pending:false;
      get ~accept:html "d1" "" [];
      List.iter (fun sub -> get "d1" sub []) ["prepare"; "p/c.txt"; "state"];
      p "== a site";
      share "e1" (folder ^ {|,"site":true|}) ~pending:true;
      get ~accept:html ~sites:true "e1" "" [];
      get ~sites:true "e1" "" [];
      p "  published: %b" (Fs.exists site_options.root);
      p "  without a sites root:";
      get ~accept:html "e1" "" []);
  Test_support.finish root
