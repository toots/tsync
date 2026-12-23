(* 02 §4.1: how many presence checks an upload sends, with the memo and with
   the index of the local manifests. *)
open Tsync_core
open Tsync_store
open Tsync_remote
open Tsync_checkout

let show fmt = Printf.printf (fmt ^^ "\n%!")
let domain = Domain_name.v "photos"
let times = { Fs.mtime = 1_000_000_000; created = 1_000_000_000 }

let root =
  Filename.concat
    (Filename.get_temp_dir_name ())
    (Printf.sprintf "tsync-manifest-index-%d" (Unix.getpid ()))

let checks = Atomic.make 0
let puts = Atomic.make 0
let silent = Atomic.make false

let counted ~gated (store : Store.t) =
  let on_chunk counter key =
    if Key.chunk_of key <> None then Atomic.incr counter
  in
  {
    store with
    head_opt =
      (fun key ->
        on_chunk checks key;
        store.head_opt key);
    put =
      (fun ?mode key body ->
        on_chunk puts key;
        store.put ?mode key body);
    capabilities =
      (fun p ->
        if Atomic.get silent then Fail.raise_ Fail.Unreachable "main is silent";
        { (store.capabilities p) with gated });
  }

(* What one process holds: its own memo and index over the same main. *)
module type Process = sig
  val upload : ?resendable:bool -> string -> Manifest.t
  val index_manifests : Mirror.t -> unit
  val drop_memo : Chunk_key.t list -> unit
end

let process ~gated () : (module Process) =
  let main =
    counted ~gated (Local.create ~name:"main" (Filename.concat root "store"))
  in
  let composite =
    Composite.create ~domain
      ~data_dir:(Filename.concat root "data")
      ~owner:true ~poke:ignore
      ~knowledge:{ is_index = Fun.const false; is_log = Fun.const false }
      [{ name = "main"; role = Main; store = main }]
  in
  (module struct
    module R = Remote.Make (struct
      let domain = domain
      let store = Composite.store composite
      let composite = composite
      let versioning = false
      let chunk_size_config = Some 8
      let max_downloads = 2
      let max_chunk_buffers = 2
    end)

    let upload ?(resendable = true) content =
      R.upload_chunks ~resendable ~name:"f" ~size:(String.length content)
        ~chunk_size:8 ~times (fun i ->
          Bytes (Bigstring.of_string (String.sub content (i * 8) 8)))

    let index_manifests mirror =
      R.index_manifests ~after:0. ~dir:(Mirror.root mirror)
        (Mirror.iter_chunks mirror)

    let drop_memo = R.drop_memo
  end)

let report label upload content =
  Atomic.set checks 0;
  Atomic.set puts 0;
  let m : Manifest.t = upload content in
  show "%-44s %d checks, %d puts" label (Atomic.get checks) (Atomic.get puts);
  m

let rec await_index () =
  if List.mem "manifest index" (Rt.running ()) then (
    Rt.sleep 0.01;
    await_index ())

let trip = "trip-001trip-002trip-003"
let notes = "note-001note-002"
let trigger = "trigger1"

let () =
  Fs.rm_rf root;
  Rt.run_sync (fun () ->
      let mirror =
        Mirror.create ~cache_root:(Filename.concat root "cache") domain
      in
      let (module First) = process ~gated:true () in
      let trip_manifest =
        report "new content" (First.upload ?resendable:None) trip
      in
      ignore (report "the same again" (First.upload ?resendable:None) trip);
      let notes_manifest = First.upload notes in
      ignore (First.upload trigger);
      Mirror.ensure_dirs mirror "albums";
      Mirror.write_file mirror "albums/trip" trip_manifest;
      (* A name filed under its escape handle. *)
      Mirror.write_file mirror "notes: a?" notes_manifest;

      let (module Memo_only) = process ~gated:true () in
      ignore
        (report "another process, first copy"
           (Memo_only.upload ?resendable:None)
           trip);
      ignore
        (report "another process, second copy"
           (Memo_only.upload ?resendable:None)
           trip);

      let (module Silent) = process ~gated:true () in
      Atomic.set silent true;
      ignore
        (report "a main that cannot say if it is gated"
           (Silent.upload ?resendable:None)
           trip);
      ignore (report "and asked again" (Silent.upload ?resendable:None) trip);
      Atomic.set silent false;

      (* The index is built without the entries that cannot be read. *)
      let unreadable =
        Filename.concat (Mirror.root mirror) "manifests/locked"
      in
      Out_channel.with_open_bin unreadable (fun oc -> output_string oc "?");
      Unix.chmod unreadable 0;
      let (module Indexed) = process ~gated:true () in
      Indexed.index_manifests mirror;
      ignore
        (report "indexed, the check that starts it"
           (Indexed.upload ?resendable:None)
           trigger);
      await_index ();
      ignore
        (report "indexed, content of a nested file"
           (Indexed.upload ?resendable:None)
           trip);
      ignore
        (report "indexed, content under a handle"
           (Indexed.upload ?resendable:None)
           notes);
      ignore
        (report "indexed, new content"
           (Indexed.upload ?resendable:None)
           "fresh001");
      Indexed.drop_memo [Manifest.key trip_manifest 0];
      ignore
        (report "after a refusal, no index"
           (Indexed.upload ?resendable:None)
           trip);

      let (module Bulk) = process ~gated:true () in
      Bulk.index_manifests mirror;
      ignore (Bulk.upload trigger);
      await_index ();
      ignore
        (report "indexed, bytes that cannot be sent again"
           (Bulk.upload ~resendable:false)
           trip);

      let (module Ungated) = process ~gated:false () in
      Ungated.index_manifests mirror;
      ignore (Ungated.upload trigger);
      await_index ();
      ignore
        (report "a main without a gate is asked"
           (Ungated.upload ?resendable:None)
           trip);
      ignore (report "and asked again" (Ungated.upload ?resendable:None) trip);

      let marked = Manifest.key trip_manifest 1 in
      (Local.create ~name:"main" (Filename.concat root "store")).put
        (Key.marker domain marked) (Bigstring.of_string "{}");
      let (module Marked) = process ~gated:true () in
      Marked.index_manifests mirror;
      ignore (Marked.upload trigger);
      await_index ();
      ignore
        (report "indexed, one chunk marked corrupt"
           (Marked.upload ?resendable:None)
           trip);
      show "files left beside the mirror: %d"
        (List.length
           (List.filter Names.is_temp_name (Fs.readdir (Mirror.root mirror)))));
  Fs.rm_rf root
