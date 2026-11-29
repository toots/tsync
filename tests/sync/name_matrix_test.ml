(* Names across filesystems (conflict-resolution §10, INV-names): a byte-exact
   peer and clients whose name trees sit on test filesystems of every profile
   (tests/support/mock_fs). After the machines settle, every one holds the same
   names and contents, and nothing a machine wrote is gone. *)

open Tsync_core
open Tsync_store
open Tsync_checkout
open Tsync_sync
open Mock_fs

let p fmt = Printf.printf (fmt ^^ "%!")
let root = Filename.temp_dir "tsync-name-matrix" ""
let d = Domain_name.v "docs"

let knowledge =
  { Composite.is_index = (fun _ -> false); is_log = (fun _ -> false) }

let failed = Hashtbl.create 8

(* Its mirror and staged trees on a fresh filesystem of [profile]. *)
let client ~store_dir ~under (profile : Mock.profile) name : (module Engine.S) =
  let base = Filename.concat under name in
  let cache_root = Filename.concat base "cache" in
  let domain = Filename.concat cache_root (Domain_name.to_string d) in
  Mock.mount profile ~at:(Filename.concat domain "manifests");
  Mock.mount profile ~at:(Filename.concat domain "staged/manifests");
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

let settle machines =
  List.iter
    (fun (n, c) ->
      pass n c;
      drain n c)
    machines;
  List.iter (fun (n, c) -> pass n c) machines

(* Every file under the domain root: its recorded path and its content. *)
let tree (module E : Engine.S) =
  let rec walk dir =
    List.concat_map
      (fun (c : Mirror.child) ->
        let path = Names.join dir c.name in
        match c.kind with
          | `File m -> [(path, Manifest.content_id m)]
          | `Dir _ -> (path ^ "/", "") :: walk path)
      (Mirror.list E.mirror dir)
  in
  List.sort compare (walk "")

let folders =
  [
    "case";
    "nfc";
    "rename";
    "folders";
    "latin1";
    "both";
    "vowels";
    "long";
    "chars";
    "emoji";
  ]

let nfc = "caf\xc3\xa9.txt"
let nfd = "cafe\xcc\x81.txt"

(* The peer's writes, in two entries: the second makes a case-change rename. *)
(* Each write on its own: one the writer's disk refuses leaves the others. *)
let first (module L : Engine.S) =
  let write l path c = attempt "peer" (fun () -> write l path c) in
  let mkdir f = attempt "peer" (fun () -> L.mkdir f ~exclusive:false) in
  let l = (module L : Engine.S) in
  List.iter mkdir folders;
  write l "case/Report.txt" "R";
  write l "case/report.txt" "r";
  write l ("nfc/" ^ nfc) "nfc";
  write l ("nfc/" ^ nfd) "nfd";
  write l "rename/X of Y.md5" "old";
  mkdir "folders/Photos";
  write l "folders/Photos/a.jpg" "a";
  mkdir "folders/photos";
  write l "folders/photos/b.jpg" "b";
  write l "latin1/caf\xe9.txt" "latin1";
  write l ("both/" ^ nfc) "utf8";
  write l "both/caf\xe9.txt" "latin1";
  write l "vowels/test.txt" "test";
  write l "vowels/tst.txt" "tst";
  write l ("long/" ^ String.make 41 'x' ^ ".txt") "long";
  write l "chars/CON.txt" "con";
  write l "chars/trail." "trail";
  write l "chars/a:b.txt" "colon";
  write l "emoji/\xf0\x9f\x98\x80.txt" "emoji"

let second (module L : Engine.S) =
  attempt "peer" (fun () -> write (module L) "rename/X Of Y.md5" "new");
  attempt "peer" (fun () -> L.delete "rename/X of Y.md5")

type scenario = { writer : Mock.profile; clients : Mock.profile list }

let named { writer; clients } =
  writer.name ^ ">"
  ^ String.concat "+" (List.map (fun (c : Mock.profile) -> c.name) clients)

let run ({ writer; clients } as scenario) =
  let under = Filename.concat root (named scenario) in
  let store_dir = Filename.concat under "store" in
  Hashtbl.reset failed;
  let peer = ("peer", client ~store_dir ~under writer "peer") in
  let others =
    List.mapi
      (fun i (prof : Mock.profile) ->
        let name = Printf.sprintf "client%d" (i + 1) in
        (name, client ~store_dir ~under prof name))
      clients
  in
  let machines = peer :: others in
  List.iter
    (fun (n, (module E : Engine.S)) ->
      attempt n (fun () -> E.start ~background:false ()))
    machines;
  List.iter (fun (n, c) -> pass n c) machines;
  first (snd peer);
  drain "peer" (snd peer);
  settle machines;
  second (snd peer);
  drain "peer" (snd peer);
  settle machines;
  settle machines;
  p "== peer %s; %s\n" writer.name
    (String.concat ", " (List.map (fun (c : Mock.profile) -> c.name) clients));
  let trees = List.map (fun (n, c) -> (n, tree c)) machines in
  let peer_tree = List.assoc "peer" trees in
  List.iter
    (fun (n, t) ->
      if n <> "peer" then
        p "  %s: %s\n" n
          (String.concat "  "
             (List.filter_map
                (fun (path, _) ->
                  if
                    String.ends_with ~suffix:"/" path
                    && not
                         (String.contains
                            (String.sub path 0 (String.length path - 1))
                            '/')
                  then None
                  else Some (String.escaped path))
                t)))
    trees;
  let contents t =
    List.sort_uniq compare
      (List.filter_map (fun (_, c) -> if c = "" then None else Some c) t)
  in
  p "  converged %b, nothing lost %b\n"
    (List.for_all (fun (_, t) -> t = peer_tree) trees)
    (List.for_all (fun (_, t) -> contents t = contents peer_tree) trees);
  List.iter
    (fun (n, errors) ->
      p "  %s failed %d times, first: %s\n" n (List.length errors)
        (String.escaped (List.nth errors (List.length errors - 1))))
    (List.sort compare (List.of_seq (Hashtbl.to_seq failed)))

let () =
  let all = Profiles.real @ Profiles.synthetic in
  let from writer clients = { writer; clients } in
  let scenarios =
    List.map
      (fun c -> from Profiles.ext4 [c])
      (List.filter (fun (c : Mock.profile) -> c.name <> "ext4") all)
    @ Profiles.
        [
          from ext4 [apfs; ntfs];
          (* Writers whose disks conflate or recode names, read on others. *)
          from latin1 [ext4; apfs];
          from apfs [ext4; ntfs];
          from ntfs [hfs; latin1];
          from vowels [apfs];
        ]
  in
  (* An argument runs only the scenario it names, as "writer>client+client". *)
  let scenarios =
    match Sys.argv with
      | [| _; only |] -> List.filter (fun s -> named s = only) scenarios
      | _ -> scenarios
  in
  Rt.run_sync (fun () -> List.iter run scenarios);
  Test_support.finish root
