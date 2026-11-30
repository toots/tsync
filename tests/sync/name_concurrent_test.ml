(* Names across filesystems, changed on two sides at once (conflict-resolution
   §4, §10 INV-names): a seed on ext4 lays out each case, machines A and B on
   test filesystems change it without seeing each other's change, and all
   three settle. Each case reports the tree every machine ends with, whether
   they agree, and whether every content written is still there but those the
   case's changes replace or remove. *)

open Tsync_core
open Tsync_sync
open Mock_fs
open Name_machines

let root = Filename.temp_dir "tsync-name-concurrent" ""

type case = {
  title : string;
  dir : string;
  seed : (module Engine.S) -> unit;
  replaced : string list;  (** seed contents A's or B's change may take away *)
  a : (module Engine.S) -> unit;
  b : (module Engine.S) -> unit;
}

(* Every content written, with its case's folder: a write the local
   filesystem refused is not among them. *)
let wrote = ref []

let write m path c =
  write m path c;
  wrote := (List.hd (String.split_on_char '/' path), c) :: !wrote

let nfc = "caf\xc3\xa9.txt"
let nfd = "cafe\xcc\x81.txt"
let mkdir (module E : Engine.S) d = E.mkdir d ~exclusive:false
let rename (module E : Engine.S) src dst = E.rename ~src ~dst ~exclusive:false
let delete (module E : Engine.S) f = E.delete f
let remove_tree (module E : Engine.S) d = E.remove_tree d

let cases =
  [
    {
      title = "both edit one side of a case pair";
      dir = "c1";
      replaced = ["seed-R"; "seed-r"];
      seed =
        (fun m ->
          write m "c1/Report.txt" "seed-R";
          write m "c1/report.txt" "seed-r");
      a = (fun m -> write m "c1/Report.txt" "a:R");
      b = (fun m -> write m "c1/report.txt" "b:r");
    };
    {
      title = "both create names differing in case";
      dir = "c2";
      replaced = [];
      seed = (fun _ -> ());
      a = (fun m -> write m "c2/Notes.txt" "a:Notes");
      b = (fun m -> write m "c2/notes.txt" "b:notes");
    };
    {
      title = "both create the NFC and NFD spellings";
      dir = "c3";
      replaced = [];
      seed = (fun _ -> ());
      a = (fun m -> write m ("c3/" ^ nfc) "a:nfc");
      b = (fun m -> write m ("c3/" ^ nfd) "b:nfd");
    };
    {
      title = "a case-only rename against an edit";
      dir = "c4";
      replaced = [];
      seed = (fun m -> write m "c4/notes.txt" "seed");
      a = (fun m -> rename m "c4/notes.txt" "c4/Notes.txt");
      b = (fun m -> write m "c4/notes.txt" "b:edit");
    };
    {
      title = "a rename onto a name the other creates in another case";
      dir = "c5";
      replaced = [];
      seed = (fun m -> write m "c5/a.txt" "seed-a");
      a = (fun m -> rename m "c5/a.txt" "c5/B.txt");
      b = (fun m -> write m "c5/b.txt" "b:new");
    };
    {
      title = "a name-clash copy deleted against an edit";
      dir = "c6";
      replaced = ["seed-r"];
      seed =
        (fun m ->
          write m "c6/Report.txt" "seed-R";
          write m "c6/report.txt" "seed-r");
      a = (fun m -> delete m "c6/report (name clash).txt");
      b = (fun m -> write m "c6/report (name clash).txt" "b:edit");
    };
    {
      title = "one side of a case pair deleted against an edit of the other";
      dir = "c7";
      replaced = ["seed-R"; "seed-r"];
      seed =
        (fun m ->
          write m "c7/Report.txt" "seed-R";
          write m "c7/report.txt" "seed-r");
      a = (fun m -> delete m "c7/report.txt");
      b = (fun m -> write m "c7/Report.txt" "b:edit");
    };
    {
      title = "a folder's case-only rename against a file added in it";
      dir = "c8";
      replaced = [];
      seed =
        (fun m ->
          mkdir m "c8/docs";
          write m "c8/docs/x.txt" "seed-x");
      a = (fun m -> rename m "c8/docs" "c8/Docs");
      b = (fun m -> write m "c8/docs/new.txt" "b:new");
    };
    {
      title = "a folder renamed onto its case pair against a move into it";
      dir = "c9";
      replaced = [];
      seed =
        (fun m ->
          mkdir m "c9/Photos";
          write m "c9/Photos/a.jpg" "seed-a";
          mkdir m "c9/photos";
          write m "c9/photos/b.jpg" "seed-b");
      a = (fun m -> rename m "c9/Photos" "c9/photos");
      b = (fun m -> rename m "c9/photos/b.jpg" "c9/Photos/b.jpg");
    };
    {
      title = "a folder removed against a file created in its other case";
      dir = "c10";
      replaced = ["seed-x"];
      seed =
        (fun m ->
          mkdir m "c10/old";
          write m "c10/old/x.txt" "seed-x");
      a = (fun m -> remove_tree m "c10/old");
      b =
        (fun m ->
          mkdir m "c10/Old";
          write m "c10/Old/y.txt" "b:y");
    };
    {
      title = "two folders in case pair, made in a folder that was there";
      dir = "c11";
      replaced = [];
      seed = (fun _ -> ());
      a =
        (fun m ->
          mkdir m "c11/Photos";
          write m "c11/Photos/a.jpg" "a:a";
          mkdir m "c11/photos";
          write m "c11/photos/b.jpg" "a:b");
      b = (fun _ -> ());
    };
    {
      title =
        "a handed-over file on a stale base, its copy's name in another case";
      dir = "c12";
      replaced = [];
      seed =
        (fun m ->
          write m "c12/Notes.txt" "seed-N";
          write m "c12/notes (conflicted copy from B).txt" "seed-c");
      a = (fun _ -> ());
      b =
        (fun (module E : Engine.S) ->
          (* A handed-over file is never refused, so it counts as written. *)
          wrote := ("c12", "b:whole") :: !wrote;
          let src = Filename.temp_file "tsync-whole" "" in
          Out_channel.with_open_bin src (fun oc -> output_string oc "b:whole");
          ignore
            (E.write_whole "c12/Notes.txt" ~src ~base:"stale" ~exclusive:false
               ()));
    };
  ]

let show t =
  String.concat "  "
    (List.map
       (fun (path, c) ->
         if c = "" then String.escaped path
         else Printf.sprintf "%s=%s" (String.escaped path) c)
       t)

let run (a_profile : Mock.profile) (b_profile : Mock.profile) =
  let under = Filename.concat root (a_profile.name ^ "+" ^ b_profile.name) in
  let store_dir = Filename.concat under "store" in
  Hashtbl.reset failed;
  wrote := [];
  let machine profile name = (name, client ~store_dir ~under profile name) in
  let seed = machine Profiles.ext4 "seed" in
  let a = machine a_profile "A" and b = machine b_profile "B" in
  let machines = [seed; a; b] in
  start machines;
  List.iter (fun c -> attempt "seed" (fun () -> mkdir (snd seed) c.dir)) cases;
  List.iter (fun c -> attempt "seed" (fun () -> c.seed (snd seed))) cases;
  settle machines;
  (* A and B change their trees before either syncs again. *)
  List.iter (fun c -> attempt "A" (fun () -> c.a (snd a))) cases;
  List.iter (fun c -> attempt "B" (fun () -> c.b (snd b))) cases;
  settle machines;
  p "== A %s, B %s\n" a_profile.name b_profile.name;
  List.iter
    (fun c ->
      let trees = List.map (fun (n, m) -> (n, tree ~dir:c.dir m)) machines in
      let seen = List.assoc "seed" trees in
      let agreed = List.for_all (fun (_, t) -> t = seen) trees in
      p "  %s: %s\n" c.dir c.title;
      if agreed then p "    all: %s\n" (show seen)
      else List.iter (fun (n, t) -> p "    %s: %s\n" n (show t)) trees;
      let kept =
        List.for_all
          (fun (dir, content) ->
            dir <> c.dir
            || List.mem content c.replaced
            || List.for_all
                 (fun (_, t) -> List.exists (fun (_, x) -> x = content) t)
                 trees)
          !wrote
      in
      p "    converged %b, nothing lost %b\n" agreed kept)
    cases;
  report_failures ()

let () =
  let pairs =
    Profiles.
      [
        (ext4, ext4);
        (ext4, apfs);
        (apfs, ext4);
        (apfs, ntfs);
        (ext4, hfs);
        (latin1, apfs);
      ]
  in
  Rt.run_sync (fun () -> List.iter (fun (a, b) -> run a b) pairs);
  Test_support.finish root
