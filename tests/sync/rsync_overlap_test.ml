(* A move within the domain whose source and target share files (05 §4.5): it is
   refused whole, since dropping a source would drop what the run just put. *)

open Tsync_core
open Tsync_sync

let p fmt = Printf.printf (fmt ^^ "%!")

let root =
  Filename.concat
    (Filename.get_temp_dir_name ())
    (Printf.sprintf "tsync-rsync-overlap-%d" (Unix.getpid ()))

let () =
  Fs.rm_rf root;
  Rt.run_sync (fun () ->
      let (module A) = Rsync_machine.client ~root "A" in
      A.start ~background:false ();
      ignore (A.resync ());
      let put rel body =
        A.create rel ~exclusive:false;
        A.write rel ~off:0 (Bigstring.of_string body);
        A.close rel
      in
      let content path =
        let h = A.open_read path in
        Fun.protect
          ~finally:(fun () -> A.close_read h)
          (fun () -> Bigstring.to_string (A.read h ~off:0 ~len:64))
      in
      let rec tree rel =
        List.concat_map
          (fun (e : A.entry) ->
            let path = Names.join rel e.name in
            if e.is_dir then tree path
            else [Printf.sprintf "%s=%s" path (content path)])
          (A.list_children rel)
      in
      let rsync ?(move = true) ?dry_run label src dst =
        let side path = { Rsync_plan.side = Domain; path } in
        (match A.rsync ~move ?dry_run ~src:(side src) ~dst:(side dst) () with
          | r ->
              p "%s: copied %d, identical %d, failed %d\n" label r.copied
                r.identical (List.length r.failed)
          | exception Fail.E f -> p "%s: refused, %s\n" label f.reason);
        A.drain ~grace:10. ();
        p "  %s\n" (String.concat " " (List.sort compare (tree "")))
      in
      put "f" "file";
      A.mkdir "a" ~exclusive:false;
      A.mkdir "a/b" ~exclusive:false;
      put "a/x" "outer";
      put "a/b/x" "inner";
      A.drain ~grace:10. ();
      rsync "a file onto itself" "f" "f";
      rsync "the same, dry" ~dry_run:true "f" "f";
      rsync "the same, copied" ~move:false "f" "f";
      rsync "a folder onto itself" "a" "a";
      (* Where the mirror takes such a path, it names the same file. *)
      List.iter
        (fun dst ->
          let side path = { Rsync_plan.side = Domain; path } in
          (try ignore (A.rsync ~move:true ~src:(side "a/x") ~dst:(side dst) ())
           with Fail.E _ -> ());
          p "a/x moved onto %s is kept: %b\n" dst (A.kind "a/x" = `File))
        ["a/./x"; "a/b/../x"];
      rsync "a folder into one it holds, a name in both" "a" "a/b";
      A.mkdir "a/b/b" ~exclusive:false;
      put "a/b/b/x" "third";
      A.drain ~grace:10. ();
      rsync "a folder onto the one holding it, a name in both" "a/b" "a";
      A.mkdir "c" ~exclusive:false;
      A.mkdir "c/d" ~exclusive:false;
      put "c/d/y" "deep";
      A.drain ~grace:10. ();
      rsync "a folder onto the one holding it, no name in both" "c/d" "c";
      rsync "a folder into a new one of its own" "c" "c/e");
  Test_support.finish root
