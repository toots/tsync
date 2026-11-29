(* Keeping offline (04 §2.3, read-path §4.8): a kept folder's files stay held,
   files and edits that arrive later included, through a rename; identical
   content elsewhere and long finite pins do not disturb it; a whole keep pass
   drops what nothing keeps any more. *)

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
    | `Pinned until when until = Float.infinity -> "pinned forever"
    | `Pinned _ -> "pinned for a while"

(* The keep pass runs detached; a bounded wait for the state it leaves. *)
let until_true f =
  let rec go n =
    if (not (f ())) && n > 0 then (
      Rt.sleep 0.05;
      go (n - 1))
  in
  go 200

let await c path expected =
  until_true (fun () -> availability c path = expected)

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
      write a "copy.txt" "alpha";
      write a "long.txt" "long";
      A.drain ~grace:10. ();
      pass b;
      p "  keep record before any keep: %b\n" (Mirror.keeps_recorded B.mirror);
      B.pin "long.txt" ~keep:(36500. *. 86400.);
      p "== keeping a folder pins what it holds\n";
      B.keep_changed ();
      B.keep_offline "notes";
      B.keep_whole ();
      await b "notes/a.txt" "pinned forever";
      show "B" b ["notes/a.txt"; "other.txt"; "long.txt"];
      p "== identical content elsewhere neither lowers nor drops it\n";
      B.pin "copy.txt" ~keep:1.;
      B.evict "copy.txt";
      show "B" b ["notes/a.txt"; "copy.txt"];
      p "== a staged file can be kept\n";
      write b "solo.txt" "mine";
      B.keep_offline "solo.txt";
      B.drain ~grace:10. ();
      B.keep_changed ();
      await b "solo.txt" "pinned forever";
      show "B" b ["solo.txt"];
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
      p "== unkeeping releases the files; a whole pass finds nothing kept\n";
      B.unkeep "papers";
      B.unkeep "solo.txt";
      B.keep_whole ();
      until_true (fun () -> not (Mirror.keeps_recorded B.mirror));
      show "B" b ["papers/a.txt"; "papers/later.txt"; "long.txt"];
      p "  kept files left: %d\n" (List.length (B.kept_files ""));
      p "  keep record: %b\n" (Mirror.keeps_recorded B.mirror);
      p "== a staged file kept before a whole pass, then renamed\n";
      write b "draft.txt" "draft";
      B.keep_offline "draft.txt";
      B.keep_whole ();
      until_true (fun () -> not (List.mem "keep pass" (Rt.running ())));
      p "  keep record after the pass: %b\n" (Mirror.keeps_recorded B.mirror);
      B.rename ~src:"draft.txt" ~dst:"final.txt" ~exclusive:false;
      B.drain ~grace:10. ();
      B.keep_changed ();
      await b "final.txt" "pinned forever";
      show "B" b ["final.txt"];
      p "  draft.txt still kept: %b\n" (Mirror.is_kept B.mirror "draft.txt");
      B.unkeep "final.txt";
      p "== unkeeping one of two kept files that share content\n";
      A.mkdir "x" ~exclusive:false;
      write a "x/one.txt" "same";
      write a "two.txt" "same";
      A.drain ~grace:10. ();
      pass b;
      B.keep_offline "x";
      B.keep_offline "two.txt";
      B.keep_whole ();
      await b "two.txt" "pinned forever";
      B.unkeep "x";
      B.evict "x/one.txt";
      show "B" b ["x/one.txt"; "two.txt"];
      B.unkeep "two.txt";
      p "== an evict made while a pass runs is not undone by it\n";
      let race = List.init 40 (fun i -> Printf.sprintf "race/f%02d.txt" i) in
      A.mkdir "race" ~exclusive:false;
      List.iter (fun f -> write a f f) race;
      A.drain ~grace:10. ();
      pass b;
      B.keep_offline "race";
      B.keep_whole ();
      B.unkeep "race";
      List.iter B.evict race;
      until_true (fun () -> not (List.mem "keep pass" (Rt.running ())));
      p "  files held after the pass: %d\n"
        (List.length
           (List.filter (fun f -> availability b f <> "online-only") race));
      A.drain ~grace:10. ();
      B.drain ~grace:10. ());
  Test_support.finish root
