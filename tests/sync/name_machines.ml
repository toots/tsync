(* Machines of one domain over one local store, each with its mirror and staged
   trees on a test filesystem (tests/support/mock_fs): what name_matrix_test
   and name_concurrent_test run. [client] makes one, [attempt] records a
   failure under the machine's name instead of raising, [settle] runs passes
   and drains until the machines have exchanged everything, and [tree] reads
   back what one holds. *)

open Tsync_core
open Tsync_store
open Tsync_checkout
open Tsync_sync
open Mock_fs

let p fmt = Printf.printf (fmt ^^ "%!")
let d = Domain_name.v "docs"

let knowledge =
  { Composite.is_index = (fun _ -> false); is_log = (fun _ -> false) }

let failed : (string, string list) Hashtbl.t = Hashtbl.create 8

(* Without [fresh], a restart: the machine keeps the filesystems it had. *)
let client ?(fresh = true) ~store_dir ~under (profile : Mock.profile) name :
    (module Engine.S) =
  let base = Filename.concat under name in
  let cache_root = Filename.concat base "cache" in
  let domain = Filename.concat cache_root (Domain_name.to_string d) in
  if fresh then (
    Mock.mount profile ~at:(Filename.concat domain "manifests");
    Mock.mount profile ~at:(Filename.concat domain "staged/manifests"));
  let data_dir = Filename.concat base "data" in
  let store = Local.create ~name:"main" store_dir in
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
    let cache_root = cache_root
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
  E.truncate path 0;
  E.write path ~off:0 (Bigstring.of_string content);
  E.close path

let attempt name f =
  match f () with
    | () -> ()
    | exception e ->
        Hashtbl.replace failed name
          (Printexc.to_string e
          :: Option.value ~default:[] (Hashtbl.find_opt failed name))

let pass name (module E : Engine.S) =
  attempt name (fun () -> ignore (E.resync ()))

let drain name (module E : Engine.S) =
  attempt name (fun () -> E.drain ~grace:10. ())

let start machines =
  List.iter
    (fun (n, (module E : Engine.S)) ->
      attempt n (fun () -> E.start ~background:false ()))
    machines;
  List.iter (fun (n, c) -> pass n c) machines

let settle machines =
  for _ = 1 to 2 do
    List.iter
      (fun (n, c) ->
        pass n c;
        drain n c)
      machines;
    List.iter (fun (n, c) -> pass n c) machines
  done

let content (module E : Engine.S) path (m : Manifest.t) =
  let h = E.open_read path in
  Fun.protect
    ~finally:(fun () -> E.close_read h)
    (fun () -> Bigstring.to_string (E.read h ~off:0 ~len:m.size))

(* Every entry under [dir]: its recorded path, and a file's content. *)
let tree ?(dir = "") (module E : Engine.S) =
  let rec walk dir =
    List.concat_map
      (fun (c : Mirror.child) ->
        let path = Names.join dir c.name in
        match c.kind with
          | `File m ->
              [(path, try content (module E) path m with _ -> "<unreadable>")]
          | `Dir _ -> (path ^ "/", "") :: walk path)
      (Mirror.list E.mirror dir)
  in
  List.sort compare (walk dir)

(* Each machine's failures, the earliest of each. *)
let report_failures () =
  List.iter
    (fun (n, errors) ->
      p "  %s failed %d times, first: %s\n" n (List.length errors)
        (String.escaped (List.nth errors (List.length errors - 1))))
    (List.sort compare (List.of_seq (Hashtbl.to_seq failed)))
