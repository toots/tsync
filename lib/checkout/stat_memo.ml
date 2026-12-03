open Tsync_core

type stamp = { ino : int; mtime : float; ctime : float }

type 'a t = {
  enabled : bool;
  weight : 'a -> int;
  budget : int;
  table : (string, 'a * stamp * int) Hashtbl.t;
  mutable held : int;
  m : Mutex.t;
}

(* A change stamped within the clock's grain of the read could leave the times
   as they were: HFS+ keeps seconds, FAT two. *)
let grain = 2.

let create ?(weight = fun _ -> 1) ~budget ~root () =
  {
    enabled = not (Fs.is_network_fs root);
    weight;
    budget;
    table = Hashtbl.create 64;
    held = 0;
    m = Mutex.create ();
  }

let stamp_of (st : Unix.LargeFile.stats) =
  { ino = st.st_ino; mtime = st.st_mtime; ctime = st.st_ctime }

let same a b = a.ino = b.ino && a.mtime = b.mtime && a.ctime = b.ctime

(* An entry whose stamp moved is dropped, so its budget goes to the next read. *)
let find t path stamp =
  Mutex.protect t.m (fun () ->
      match Hashtbl.find_opt t.table path with
        | Some (v, s, _) when same s stamp -> Some v
        | Some (_, _, w) ->
            Hashtbl.remove t.table path;
            t.held <- t.held - w;
            None
        | None -> None)

(* ponytail: once the budget is reached, what is held stays and nothing new is
   remembered, so a walk larger than the budget keeps a stable share of it; an
   LRU if trees past it show in profiles. *)
let remember t path stamp v =
  let w = t.weight v in
  Mutex.protect t.m (fun () ->
      if (not (Hashtbl.mem t.table path)) && t.held + w <= t.budget then (
        Hashtbl.replace t.table path (v, stamp, w);
        t.held <- t.held + w))

let find_or_read t path st read =
  if not t.enabled then read ()
  else (
    let stamp = stamp_of st in
    match find t path stamp with
      | Some v -> v
      | None ->
          let v = read () in
          if Float.max stamp.mtime stamp.ctime < Unix.gettimeofday () -. grain
          then remember t path stamp v;
          v)
