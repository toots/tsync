open Tsync_core
open Tsync_store
module R = Tsync_status.Status_report

type counts = {
  whole : bool;  (** every chunk was counted, none estimated *)
  chunks : int;
  bytes : int;
  manifests : int;
  at : float;
}

type t = {
  m : Mutex.t;
  mutable last : counts option;
  mutable error : string option;
  mutable walking : bool;
}

let create () =
  { m = Mutex.create (); last = None; error = None; walking = false }

let shards = 4096
let sampled_every = 64

(* A sample of a store this small says little: one listing counts it, made only
   once the sample says so, since a local store reads a whole area to list it. *)
let small_store = 5000

(* ponytail: the manifest listing is held whole, a few hundred bytes an object;
   page it if the store seam ever lists from a key. *)
let count (store : Store.t) d ~exact =
  let bytes_of = List.fold_left (fun n (e : Store.entry) -> n + e.size) 0 in
  let every = if exact then 1 else sampled_every in
  let rec area shard (chunks, bytes) =
    if shard >= shards then (chunks * every, bytes * every)
    else (
      Stop.check ();
      let listed =
        store.list_prefix (Key.shard_prefix d (Printf.sprintf "%03x" shard))
      in
      area (shard + every) (chunks + List.length listed, bytes + bytes_of listed))
  in
  let ((chunks, _) as sampled) = area 0 (0, 0) in
  let small =
    if exact || chunks > small_store then None
    else (
      Stop.check ();
      let listed =
        store.list_prefix ~max_keys:(small_store + 1) (Key.chunks d)
      in
      if List.length listed > small_store then None
      else Some (List.length listed, bytes_of listed))
  in
  let whole = exact || small <> None in
  let chunks, bytes = Option.value ~default:sampled small in
  Stop.check ();
  let manifests =
    List.fold_left
      (fun n (e : Store.entry) ->
        if Key.is_internal_leaf (Key.leaf e.key) then n else n + 1)
      0
      (store.list_prefix (Key.manifests d))
  in
  { whole; chunks; bytes; manifests; at = Rt.now () }

let walk t store d ~exact () =
  let result =
    match count store d ~exact with
      | c -> Ok c
      | exception e when Rt.is_cancelled e || e = Stop.Stopping ->
          Mutex.protect t.m (fun () -> t.walking <- false);
          raise e
      | exception e -> Error (Fail.classify e).reason
  in
  Mutex.protect t.m (fun () ->
      t.walking <- false;
      match result with
        | Ok c ->
            t.last <- Some c;
            t.error <- None
        | Error reason -> t.error <- Some reason)

(* 07 §5.5: an answer never waits for a count. *)
let ask t (store : Store.t) d ~exact ~reload : R.totals =
  let start =
    Mutex.protect t.m (fun () ->
        let start =
          (t.last = None || reload)
          && (not t.walking)
          && not (Health.is_held store.health)
        in
        if start then t.walking <- true;
        start)
  in
  if start then Rt.spawn ~name:"store totals" (walk t store d ~exact);
  Mutex.protect t.m (fun () ->
      let last f = Option.map f t.last in
      {
        R.exact = Option.fold ~none:exact ~some:(fun c -> c.whole) t.last;
        refreshing = t.walking;
        chunks = last (fun c -> c.chunks);
        bytes = last (fun c -> c.bytes);
        manifests = last (fun c -> c.manifests);
        sampled_ago = last (fun c -> Rt.now () -. c.at);
        error =
          (if t.last = None && Health.is_held store.health then
             Some "the store is held down"
           else t.error);
      })
