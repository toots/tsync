(* Keeping offline (04 §2.3, read-path §4.8): a kept folder's files stay pinned
   forever, files and edits that arrive later included, through a rename; a
   whole keep pass lowers what nothing keeps any more. *)

open Tsync_core
open Tsync_store
open Tsync_checkout
open Tsync_sync

let p fmt = Printf.printf fmt

let root =
  Filename.concat
    (Filename.get_temp_dir_name ())
    (Printf.sprintf "tsync-keep-offline-%d" (Unix.getpid ()))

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
    let client_uuid = Identity.client_uuid data_dir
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

let write (module E : Engine.S) path content =
  E.create path ~exclusive:false;
  E.write path ~off:0 (Bigstring.of_string content);
  E.close path

let pass (module E : Engine.S) =
  match E.resync () with
    | _ -> ()
    | exception e -> p "pass failed: %s\n" (Printexc.to_string e)

let availability (module E : Engine.S) path =
  match E.availability path with
    | `Online_only -> "online-only"
    | `Cached -> "cached"
    | `Pinned until when until >= Cache.pin_forever -> "pinned forever"
    | `Pinned _ -> "pinned for a while"

(* The keep pass runs detached; a bounded wait for the state it leaves. *)
let await c path expected =
  let rec go n =
    if availability c path <> expected && n > 0 then (
      Rt.sleep 0.05;
      go (n - 1))
  in
  go 200

let show name c paths =
  List.iter
    (fun path -> p "  %s %-16s %s\n" name path (availability c path))
    paths

let () =
  Fs.rm_rf root;
  Rt.run_sync (fun () ->
      let a = client "A" and b = client "B" in
      let (module A) = a and (module B) = b in
      A.start ~background:false ();
      B.start ~background:false ();
      A.mkdir "notes" ~exclusive:false;
      write a "notes/a.txt" "alpha";
      write a "other.txt" "other";
      A.drain ~grace:10. ();
      pass b;
      p "== keeping a folder pins what it holds\n";
      B.keep_changed ();
      B.keep_offline "notes";
      B.keep_whole ();
      await b "notes/a.txt" "pinned forever";
      show "B" b ["notes/a.txt"; "other.txt"];
      p "== a file arriving beneath it, and a remote edit, are kept too\n";
      write a "notes/new.txt" "fresh";
      write a "notes/a.txt" "alpha, edited";
      A.drain ~grace:10. ();
      pass b;
      B.keep_changed ();
      await b "notes/new.txt" "pinned forever";
      await b "notes/a.txt" "pinned forever";
      show "B" b ["notes/a.txt"; "notes/new.txt"];
      p "== the keep follows a remote rename\n";
      A.rename ~src:"notes" ~dst:"papers" ~exclusive:false;
      A.drain ~grace:10. ();
      pass b;
      write a "papers/later.txt" "later";
      A.drain ~grace:10. ();
      pass b;
      B.keep_changed ();
      await b "papers/later.txt" "pinned forever";
      show "B" b ["papers/a.txt"; "papers/later.txt"];
      p "  kept above papers/later.txt: %s\n"
        (Option.value ~default:"none" (B.kept_above "papers/later.txt"));
      p "== unkeeping lets the next whole pass lower the pins\n";
      B.unkeep "papers";
      B.keep_whole ();
      await b "papers/a.txt" "pinned for a while";
      show "B" b ["papers/a.txt"; "papers/later.txt"];
      p "  kept files left: %d\n" (List.length (B.kept_files ""));
      A.drain ~grace:10. ();
      B.drain ~grace:10. ());
  Test_support.finish root
