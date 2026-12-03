(* What [take] and a state's listing cost over many changed keys: a command
   past the batch limit is never tested for applicability, and listing a
   folder costs what that folder holds. *)

open Tsync_core
module A = Algebra

let p fmt = Printf.printf fmt
let id n = Folder_id.mint ~uuid:"aaaaaaaaaaaaaaaa" ~counter:n
let place n = { A.parent = Folder_id.root; name = Printf.sprintf "d%d" n }
let folders = 1000
let limit = 10

let take_listings () =
  let listings = ref 0 in
  let base : unit A.base =
    {
      file = (fun _ -> None);
      folder =
        (fun i ->
          List.find_map
            (fun n -> if id n = i then Some (place n) else None)
            (List.init folders Fun.id));
      folder_at = (fun _ -> None);
      children =
        (fun _ ->
          incr listings;
          []);
    }
  in
  let removals =
    List.init folders (fun n -> `Folder (id n, Some (place n), None))
  in
  let steps, left =
    A.take ~limit ~temp:Folder_id.to_string (A.of_base base) removals
  in
  p "take of %d among %d folder removals: %d set, %d left, %d listings\n" limit
    folders (List.length steps) (List.length left) !listings

let changed_files = 10_000

let listing_words () =
  let into = id 1 and other = id 2 in
  let t =
    A.apply A.empty
      (`Folder (into, None, Some (place 1))
      :: `Folder (other, None, Some (place 2))
      :: List.init changed_files (fun n ->
          `File ({ A.parent = into; name = string_of_int n }, None, Some ())))
  in
  let children = (A.to_base t).children in
  let before = Gc.minor_words () in
  let listed = children other in
  let words = Gc.minor_words () -. before in
  p "an empty folder beside %d changed files: %d keys, %s 1000 words\n"
    changed_files (List.length listed)
    (if words < 1000. then "under" else "over")

let () =
  take_listings ();
  listing_words ()
