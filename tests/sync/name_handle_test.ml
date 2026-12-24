(* Two names of one folder with one escape handle (01 §2.8,
   conflict-resolution §4.1), as files and as folders: each made on its own
   machine offline, then exchanged, and made again on one machine. *)

open Tsync_core
open Mock_fs
open Name_machines

let root = Filename.temp_dir "tsync-name-handle" ""

(* XXH3 multiplies the first eight bytes of a block, xored with its secret, by
   the next eight: bytes equal to the secret make the product 0 whatever
   follows. No filesystem stores the names as they are: they hold a '*'. *)
let colliding letter =
  "\xb8\xfe\x6c\x39\x23\xa4\x4b\xbe" ^ String.make 8 letter ^ "*and the end.txt"

let a = colliding 'a'
let b = colliding 'b'

(* The names without their unprintable head. *)
let shown path =
  String.concat "/"
    (List.map
       (fun leaf ->
         if String.length leaf > 8 && leaf.[0] = '\xb8' then
           String.sub leaf 8 (String.length leaf - 8)
         else leaf)
       (String.split_on_char '/' path))

let show (n, m) dir =
  p "  %s: %s\n" n
    (String.concat " | "
       (List.map (fun (path, c) -> shown path ^ "=" ^ c) (tree ~dir m)))

let () =
  if a = b || Names.handle a <> Names.handle b || Names.storable a then
    failwith "the two names do not share a handle";
  let store_dir = Filename.concat root "store" in
  let machine name = (name, client ~store_dir ~under:root Profiles.ext4 name) in
  let one = machine "one" and two = machine "two" in
  let (module A) = snd one and (module B) = snd two in
  Rt.run_sync (fun () ->
      start [one; two];
      let case what dir make_a make_b =
        p "== %s\n" what;
        attempt "one" (fun () -> A.mkdir dir ~exclusive:false);
        settle [one; two];
        attempt "one" make_a;
        attempt "two" make_b;
        settle [one; two];
        List.iter (fun m -> show m dir) [one; two];
        report_failures ();
        Hashtbl.reset failed
      in
      case "two files" "files"
        (fun () -> write (snd one) ("files/" ^ a) "from one")
        (fun () -> write (snd two) ("files/" ^ b) "from two");
      case "two folders" "folders"
        (fun () ->
          A.mkdir ("folders/" ^ a) ~exclusive:false;
          write (snd one) ("folders/" ^ a ^ "/x") "from one")
        (fun () ->
          B.mkdir ("folders/" ^ b) ~exclusive:false;
          write (snd two) ("folders/" ^ b ^ "/y") "from two");
      case "a file and a folder" "both"
        (fun () -> write (snd one) ("both/" ^ a) "from one")
        (fun () ->
          B.mkdir ("both/" ^ b) ~exclusive:false;
          write (snd two) ("both/" ^ b ^ "/y") "from two");
      p "== the second name made on the machine that holds the first\n";
      attempt "one" (fun () -> A.mkdir "local" ~exclusive:false);
      attempt "one" (fun () -> write (snd one) ("local/" ^ a) "first");
      p "  %s\n"
        (match write (snd one) ("local/" ^ b) "second" with
          | () -> "made"
          | exception Fail.E { kind = Exists; _ } -> "refused: exists"
          | exception e -> String.escaped (Printexc.to_string e));
      settle [one; two];
      show one "local";
      report_failures ();
      Hashtbl.reset failed;
      p "== a machine that joins later\n";
      let late = machine "late" in
      start [late];
      settle [one; two; late];
      p "  holds what the first holds: %b\n"
        (tree (snd late) = tree (snd one) && tree (snd late) <> []);
      report_failures ());
  Test_support.finish root
