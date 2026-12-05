(* 08 §3.7: a list_dir page reads its folder's id once and each row's entry
   once, and serves the rows a stat of each child answers. *)

open Tsync_core
open Tsync_owner
open Tsync_protocol

let p fmt = Printf.printf (fmt ^^ "\n%!")
let root = Printf.sprintf "/tmp/tsync-list-dir-rows-%d" (Unix.getpid ())
let home = Filename.concat root "home"

let () =
  Fs.rm_rf root;
  List.iter
    (fun d -> Fs.mkdir_p ~perm:0o700 (Filename.concat root d))
    ["home"; "data"; "cache"];
  Unix.putenv "HOME" home;
  Unix.putenv "XDG_DATA_HOME" (Filename.concat root "data");
  Unix.putenv "XDG_CACHE_HOME" (Filename.concat root "cache")

let json_path p = Yojson.Safe.to_string (`String p)

let config =
  Tsync_config.Config.of_string
    (Printf.sprintf
       {|{"name":"test","domains":[
  {"name":"docs","symlinks":"keep","versioning":true,"extensions":[],"frontends":["http-proxy"],
   "backends":[{"type":"local","name":"main","role":"main","path":%s}]}]}|}
       (json_path (Filename.concat root "store")))

let folder_ids = ref 0
let resolutions = ref 0

let counted (module E : Tsync_sync.Engine.S) : (module Tsync_sync.Engine.S) =
  (module struct
    include E

    let folder_id path =
      incr folder_ids;
      E.folder_id path

    let stat path =
      incr resolutions;
      E.stat path

    let availability path =
      incr resolutions;
      E.availability path

    let stat_with_availability path =
      incr resolutions;
      E.stat_with_availability path
  end)

let handler () =
  let dom = List.hd config.Tsync_config.Config.domains in
  let domain = Tsync_domain.Domain.build ~owner:true config dom in
  let engine = Tsync_domain.Domain.engine domain in
  let (module E : Tsync_sync.Engine.S) = engine in
  E.start ~background:false ();
  ( Handler.create ~domain ~engine:(counted engine) ~hooks:Handler.no_hooks
      ~background:ignore
      ~publish:(fun _ -> 0)
      ~stats:(fun _ -> assert false)
      ~stop:ignore ~dest_roots:[home] ~staging_roots:[home] (),
    E.drain )

let () =
  Rt.run_sync (fun () ->
      let h, drain = handler () in
      let folder =
        (Handler.call h
           (Protocol.Mkdir
              {
                at = { parent_ref = "root"; name = "f" };
                exclusive = true;
                aside = false;
              }))
          .item
          .ref_
      in
      let create name =
        ignore
          (Handler.call h
             (Protocol.Create
                { at = { parent_ref = folder; name }; exclusive = true }))
      in
      List.iter create ["a"; "b"; "c"];
      ignore
        (Handler.call h
           (Protocol.Mkdir
              {
                at = { parent_ref = folder; name = "sub" };
                exclusive = true;
                aside = false;
              }));
      ignore
        (Handler.call h
           (Protocol.Symlink
              {
                at = { parent_ref = folder; name = "link" };
                link_target = "a";
                exclusive = true;
              }));
      ignore (Handler.call h (Protocol.Sync { full = false }));
      create "staged";
      (* A staged file's content id appears once its upload is done, so a page
         and a stat taken around that moment would disagree. *)
      let rec uploaded n =
        let r = Handler.call h (Protocol.Stat (Rel "f/staged")) in
        if r.content_id = None then (
          if n = 0 then failwith "the staged file was never uploaded";
          Rt.sleep 0.01;
          uploaded (n - 1))
      in
      uploaded 500;
      let rec pages after =
        folder_ids := 0;
        resolutions := 0;
        let page =
          Handler.call h
            (Protocol.List_dir
               { dir = Rel "f"; after; limit = Some 4; pull = `Never })
        in
        p "after %s: [%s], %d folder id reads, %d entry resolutions"
          (Option.value ~default:"-" after)
          (String.concat " "
             (List.map (fun (r : Protocol.row) -> r.name) page.items))
          !folder_ids !resolutions;
        let stat_rows =
          List.map
            (fun (r : Protocol.row) ->
              Handler.call h (Protocol.Stat (Rel ("f/" ^ r.name))))
            page.items
        in
        p "  rows as stat answers them: %b" (stat_rows = page.items);
        Option.iter (fun n -> pages (Some n)) page.next
      in
      pages None;
      drain ());
  Fs.rm_rf root
