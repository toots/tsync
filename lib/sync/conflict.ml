let with_tag ~is_dir leaf tag =
  if is_dir then leaf ^ tag
  else (
    match String.rindex_opt leaf '.' with
      | Some i when i > 0 ->
          String.sub leaf 0 i ^ tag ^ String.sub leaf i (String.length leaf - i)
      | _ -> leaf ^ tag)

let name ~client ~is_dir leaf n =
  with_tag ~is_dir leaf
    (if n <= 1 then Printf.sprintf " (conflicted copy from %s)" client
     else Printf.sprintf " (conflicted copy %d from %s)" n client)

let clash_name ~is_dir leaf n =
  with_tag ~is_dir leaf
    (if n <= 1 then " (name clash)" else Printf.sprintf " (name clash %d)" n)

(* A filesystem that takes every candidate for a held name (conflict-resolution
   §5) has no free name to give. *)
let max_candidates = 1000

let rec first_free ~taken candidate n =
  let c = candidate n in
  if not (taken c) then c
  else if n >= max_candidates then
    raise
      (Tsync_core.Fail.E
         (Tsync_core.Fail.make ~op:"conflict" Refused
            (Printf.sprintf "no free name for %S in its folder" (candidate 1))))
  else first_free ~taken candidate (n + 1)

let free ?(n = 1) ~client ~is_dir ~taken leaf =
  first_free ~taken (name ~client ~is_dir leaf) n

let free_clash ~is_dir ~taken leaf =
  first_free ~taken (clash_name ~is_dir leaf) 1
