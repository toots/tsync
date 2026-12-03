(* What repairing a merge costs (change-algebra Definition 7): after each
   repair only the keys it can affect are checked again, so a merge with many
   clashes reads the base a bounded number of times per repair. *)

open Tsync_core
module A = Algebra

let p fmt = Printf.printf fmt
let id n = Folder_id.mint ~uuid:"aaaaaaaaaaaaaaaa" ~counter:n
let place n = { A.parent = Folder_id.root; name = Printf.sprintf "d%04d" n }

let aside ~taken ~is_dir:_ name =
  let rec free n =
    let candidate = Printf.sprintf "%s (%d)" name n in
    if taken candidate then free (n + 1) else candidate
  in
  free 1

(* Each of [clashes] local folders meets a file the main made at its name. *)
let clashing clashes =
  let reads = ref 0 in
  let by_place = Hashtbl.create clashes and by_id = Hashtbl.create clashes in
  List.iter
    (fun n ->
      Hashtbl.replace by_place (place n) (id n);
      Hashtbl.replace by_id (id n) (place n))
    (List.init clashes Fun.id);
  let base : int A.base =
    {
      file = (fun _ -> None);
      folder = Hashtbl.find_opt by_id;
      folder_at =
        (fun at ->
          incr reads;
          Hashtbl.find_opt by_place at);
      children =
        (fun d ->
          if Folder_id.is_root d then
            List.init clashes (fun n -> `Folder (id n))
          else []);
    }
  in
  let merged =
    A.merge ~equal:Int.equal ~alike:Int.equal
      ~join:(fun a _ -> a)
      ~aside ~l:base
      ~before:(List.init clashes (fun n -> `Folder (id n, None, None)))
      ~theirs:(List.init clashes (fun n -> `File (place n, None, Some n)))
      ()
  in
  let moved =
    List.length
      (List.filter
         (function `Folder (_, Some _, Some _) -> true | _ -> false)
         merged.local)
  in
  p "%4d clashes: %d folders moved aside, %d folder_at reads\n" clashes moved
    !reads

let () = List.iter clashing [10; 100; 1000]
