(* Rsync of a local file moved into the domain (05 §4.5): the source goes once
   the change is committed, and only if it is still the file that was read. *)

open Tsync_core
open Tsync_store
open Tsync_sync

let p fmt = Printf.printf fmt

let root =
  Filename.concat
    (Filename.get_temp_dir_name ())
    (Printf.sprintf "tsync-rsync-move-%d" (Unix.getpid ()))

let d = Domain_name.v "docs"

let knowledge =
  { Composite.is_index = (fun _ -> false); is_log = (fun _ -> false) }

let client name : (module Engine.S) =
  let data_dir = Filename.concat root (name ^ "/data") in
  let store = Local.create ~name:"main" (Filename.concat root "store") in
  let composite =
    Composite.create ~domain:d ~data_dir ~owner:true ~poke:ignore ~knowledge
      [{ name = "main"; role = Main; store }]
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

let () =
  Fs.rm_rf root;
  let src = Filename.concat root "src" in
  Fs.mkdir_p src;
  let path = Filename.concat src "a.txt" in
  let write body =
    Out_channel.with_open_bin path (fun oc -> output_string oc body)
  in
  let main = Local.create ~name:"main" (Filename.concat root "store") in
  let chunk body =
    Key.chunk d (Chunk_key.of_bigstring (Bigstring.of_string body))
  in
  Rt.run_sync (fun () ->
      let (module A) = client "A" in
      A.start ~background:false ();
      ignore (A.resync ());
      let move ?cancelled label rel =
        let r =
          A.rsync ?cancelled ~move:true
            ~src:{ Rsync_plan.side = Local; path }
            ~dst:{ Rsync_plan.side = Domain; path = rel }
            ()
        in
        p "%s: copied %d, uncommitted %d, source kept: %b\n" label r.copied
          r.uncommitted (Sys.file_exists path);
        List.iter (fun (_, why) -> p "  failed: %s\n" why) r.failed
      in
      write "one";
      move "a plain move" "one.txt";
      ignore (main.delete (chunk "one"));
      write "one";
      move "its chunk collected since" "two.txt";
      move "the same move again" "two.txt";
      p "the main holds the chunk: %b\n" (main.head_opt (chunk "one") <> None);
      write "new";
      let edited = ref false in
      move "the source edited before the commit" "three.txt"
        ~cancelled:(fun () ->
          if A.kind "three.txt" = `File && not !edited then (
            edited := true;
            write "edit");
          false);
      A.set_paused true;
      write "wait";
      move "the domain paused" "four.txt";
      A.set_paused false;
      A.drain ~grace:10. ());
  Test_support.finish root
