(* The image of a link's card (spec http-proxy §A9.8) on a domain with its own
   logo and on one without. *)

open Tsync_core
open Tsync_store
module S = Tsync_http_proxy.Share_server
module Server = Tsync_http.Server

let p fmt = Printf.printf (fmt ^^ "\n")
let d = Domain_name.v "photos"
let logo = "the domain's logo"
let jpeg = Contract.jpeg ~w:800 ~h:450 ()

let root =
  Filename.concat
    (Filename.get_temp_dir_name ())
    (Printf.sprintf "tsync-share-logo-%d" (Unix.getpid ()))

let request =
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

let () =
  Fs.rm_rf root;
  Rt.run_sync (fun () ->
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
      let put k v = C.store.put k (Bigstring.of_string v) in
      let share token fields =
        put
          (Option.get (Key.share token))
          (Yojson.Safe.to_string
             (`Assoc
                ([
                   ("v", `Int 1);
                   ("domain", `String "photos");
                   ("expires", `Int 9_999_999_999);
                 ]
                @ fields)))
      in
      share "a1"
        [
          ("type", `String "dir");
          ("folderId", `String ".tsync-root");
          ("filename", `String "photos.zip");
        ];
      share "a2"
        [
          ("type", `String "file");
          ( "key",
            `String (Key.to_string (Key.child d Folder_id.root "clip.mp4")) );
          ("filename", `String "clip.mp4");
        ];
      put (Option.get (Key.share_preview d "a2")) jpeg;
      let show what server token =
        let r =
          S.handle server ~tls:false ~max_zip_members:10 ~token ~sub:"preview"
            request []
        in
        let body =
          match r.body with
            | String s -> s
            | Bigstring b -> Bigstring.to_string b
            | _ -> failwith "a whole body expected"
        in
        p "%s: %d %s, %s" what r.status
          (List.assoc "content-type" r.headers)
          (if body = logo then "its logo"
           else if body = Lazy.force S.card then "the tsync logo"
           else if body = jpeg then "its own picture"
           else "something else")
      in
      let custom = S.of_context ~logo (module C)
      and plain = S.of_context (module C) in
      show "a folder, with a logo" custom "a1";
      show "a folder, without" plain "a1";
      show "a video with a preview, with a logo" custom "a2");
  Fs.rm_rf root
