(* A whole-file fetch runs its groups a few at once and never more: each GET
   waits until the store double has seen four in flight, so a fetch running
   them one at a time shows a peak of one. *)

open Tsync_core
open Tsync_checkout

let p fmt = Printf.printf (fmt ^^ "\n%!")
let chunk_size = 16
let expected_width = 4

let root =
  Filename.concat
    (Filename.get_temp_dir_name ())
    (Printf.sprintf "tsync-cache-fetch-width-%d" (Unix.getpid ()))

type store = {
  bodies : (string, Bigstring.t) Hashtbl.t;
  in_flight : int Atomic.t;
  peak : int Atomic.t;
  gets : int Atomic.t;
  full : unit Rt.Promise.t;
  failing : string option;
}

let new_store ?failing bodies =
  {
    bodies;
    in_flight = Atomic.make 0;
    peak = Atomic.make 0;
    gets = Atomic.make 0;
    full = Rt.Promise.create ();
    failing;
  }

let rec raise_peak peak n =
  let seen = Atomic.get peak in
  if n > seen && not (Atomic.compare_and_set peak seen n) then raise_peak peak n

(* The timeout only lets a fetch below the expected width finish, slowly. *)
let wait_until_full s =
  try Rt.with_timeout 1. (fun () -> Rt.Promise.await s.full)
  with Rt.Timeout -> ignore (Rt.Promise.try_resolve s.full ())

let get_whole s ck =
  Atomic.incr s.gets;
  let n = Atomic.fetch_and_add s.in_flight 1 + 1 in
  raise_peak s.peak n;
  if n >= expected_width then ignore (Rt.Promise.try_resolve s.full ());
  Fun.protect ~finally:(fun () -> Atomic.decr s.in_flight) @@ fun () ->
  if s.failing = Some (Chunk_key.to_string ck) then failwith "store down";
  wait_until_full s;
  Hashtbl.find s.bodies (Chunk_key.to_string ck)

let file bodies ~groups =
  let keys =
    List.init groups (fun i ->
        let body = Bigstring.of_string (Printf.sprintf "chunk %010d" i) in
        let ck = Chunk_key.of_bigstring body in
        Hashtbl.replace bodies (Chunk_key.to_string ck) body;
        ck)
  in
  Manifest.make ~name:"f" ~size:(groups * chunk_size)
    ~times:{ mtime = 0; created = 0 } ~chunk_size keys

let cache name s =
  Cache.create
    ~cache_root:(Filename.concat root name)
    ~domain:(Domain_name.v "d") ~cc:chunk_size
    ~fast:(fun () -> true)
    ~get_whole:(get_whole s)
    ~get_range:(fun _ _ _ -> failwith "no range reads")
    ~cap:None

let whole_groups c m =
  List.length (List.filter (Cache.is_whole c) (Cache.group_keys c m))

let fetch_file ~groups =
  let bodies = Hashtbl.create 64 in
  let m = file bodies ~groups in
  let s = new_store bodies in
  let c = cache (Printf.sprintf "plain-%d" groups) s in
  let fetched = Atomic.make 0 in
  Cache.fetch ~fetched:(fun n -> ignore (Atomic.fetch_and_add fetched n)) c m;
  p "%d groups: peak %d in flight, %d gets, %d whole, %d of %d bytes reported"
    groups (Atomic.get s.peak) (Atomic.get s.gets) (whole_groups c m)
    (Atomic.get fetched) m.size

let fetch_twice_at_once () =
  let bodies = Hashtbl.create 64 in
  let m = file bodies ~groups:16 in
  let s = new_store bodies in
  let c = cache "twice" s in
  ignore (Rt.both (fun () -> Cache.fetch c m) (fun () -> Cache.fetch c m));
  p "two fetches of 16 groups at once: %d gets" (Atomic.get s.gets)

let fetch_with_failing_group () =
  let bodies = Hashtbl.create 64 in
  let m = file bodies ~groups:16 in
  let failing = Chunk_key.to_string (Manifest.key m 5) in
  let s = new_store ~failing bodies in
  let c = cache "failing" s in
  (match Cache.fetch c m with
    | () -> p "a failing group: the fetch succeeded"
    | exception Failure e -> p "a failing group: the fetch raised %S" e);
  p "its body is not whole: %b, peak %d in flight"
    (not (Cache.is_whole c (List.nth (Cache.group_keys c m) 5)))
    (Atomic.get s.peak)

(* Rt.all stops waiting for its children once its own fiber is cancelled, so
   they unwind just after the fetch returns. *)
let unwound s =
  let rec poll tries =
    Atomic.get s.in_flight = 0
    || tries > 0
       &&
       (Rt.sleep 0.01;
        poll (tries - 1))
  in
  poll 100

let cancel_stalled_fetch () =
  let bodies = Hashtbl.create 64 in
  let m = file bodies ~groups:16 in
  let s = new_store bodies in
  let stalled = Rt.Promise.create () in
  let c =
    Cache.create
      ~cache_root:(Filename.concat root "stalled")
      ~domain:(Domain_name.v "d") ~cc:chunk_size
      ~fast:(fun () -> true)
      ~get_whole:(fun _ ->
        Atomic.incr s.in_flight;
        Fun.protect
          ~finally:(fun () -> Atomic.decr s.in_flight)
          (fun () -> Rt.Promise.await stalled))
      ~get_range:(fun _ _ _ -> failwith "no range reads")
      ~cap:None
  in
  (match Rt.with_timeout 0.2 (fun () -> Cache.fetch c m) with
    | () -> p "a stalled fetch: finished"
    | exception Rt.Timeout -> p "a stalled fetch: timed out");
  p "its gets are cancelled too: %b" (unwound s)

let () =
  Fs.rm_rf root;
  Fs.mkdir_p root;
  Rt.run_sync (fun () ->
      List.iter (fun groups -> fetch_file ~groups) [1; 4; 64];
      fetch_twice_at_once ();
      fetch_with_failing_group ();
      cancel_stalled_fetch ());
  Test_support.finish root
