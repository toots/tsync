(* A staged manifest that does not decode (spec 04 §2.5, §4.10): set aside at
   owner start with its bodies kept, reported with the file it stood for until
   the user deletes it, and its bodies released at the owner start after. *)

open Tsync_core
open Tsync_sync
open Mock_fs
open Name_machines

let root = Filename.temp_dir "tsync-set-aside-edit" ""
let domain = Filename.concat root "a/cache/docs"
let manifest = Filename.concat domain "staged/manifests/Notes/plan.txt"

let owner ~fresh =
  let ((module E : Engine.S) as a) =
    client ~fresh
      ~store_dir:(Filename.concat root "store")
      ~under:root Profiles.apfs "a"
  in
  attempt "a" (fun () -> E.start ~background:false ());
  a

let staged_bodies () =
  List.length
    (List.concat_map
       (fun kind ->
         Option.value ~default:[]
           (Fs.readdir_opt (Filename.concat domain ("staged/" ^ kind))))
       ["chunks"; "whole"])

let reported (module E : Engine.S) = (E.activity ()).set_aside

let report what a =
  p "%s: %d staged bodies, reported: [%s]\n" what (staged_bodies ())
    (String.concat "; "
       (List.map
          (fun (file, path) -> file ^ " at " ^ Filename.basename path)
          (reported a)))

let () =
  Rt.run_sync (fun () ->
      let ((module E) as a) = owner ~fresh:true in
      (* An upload would write the manifest again, whole, after it is torn. *)
      E.set_paused true;
      E.mkdir "Notes" ~exclusive:false;
      write a "Notes/plan.txt" "unpublished";
      report "an edit staged" a;
      let body = Fs.read_file manifest in
      Fs.replace manifest (String.sub body 0 (String.length body - 1));
      let a = owner ~fresh:false in
      report "an owner start on its torn manifest" a;
      List.iter (fun (_, path) -> ignore (Fs.release path)) (reported a);
      report "the reported file deleted" a;
      report "the owner start after" (owner ~fresh:false);
      report_failures ());
  Test_support.finish root
