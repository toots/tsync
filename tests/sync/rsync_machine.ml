(* One client over a local main, for the rsync tests. *)

open Tsync_core
open Tsync_store
open Tsync_sync

let d = Domain_name.v "docs"

let client ~root name : (module Engine.S) =
  let data_dir = Filename.concat root (name ^ "/data") in
  let composite =
    Composite.create ~domain:d ~data_dir ~owner:true ~poke:ignore
      ~knowledge:{ is_index = (fun _ -> false); is_log = (fun _ -> false) }
      [
        {
          name = "main";
          role = Main;
          store = Local.create ~name:"main" (Filename.concat root "store");
        };
      ]
  in
  let module C = struct
    let domain = d
    let store = Composite.store composite
    let composite = composite
    let versioning = true
    let chunk_size_config = Some 4
    let max_downloads = 4
    let max_chunk_buffers = 4
    let cache_root = Filename.concat root (name ^ "/cache")
    let data_dir = data_dir
    let client_uuid = Tsync_checkout.Identity.client_uuid data_dir
    let client_name = name
    let cache_chunk_size = 8
    let max_cache = None
    let max_uploads = 1
    let read_only = false
    let symlinks = `Keep
    let lazy_tree = false
    let projects_all = false
    let settings _ = (Tuning.default, symlinks)
  end in
  (module Engine.Make (C))
