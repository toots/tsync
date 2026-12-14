type t = {
  resident : int;
  private_ : int;
  swapped : int;
  anonymous : int option;
  file_backed : int option;
  heap : int;
  top_heap : int;
  stacks : int;
  minor_collections : int;
  major_collections : int;
  cpu_seconds : float;
}

external memory_split : unit -> int * int = "tsync_memory_split"
external trim : unit -> unit = "tsync_malloc_trim"

let known n = if n < 0 then None else Some n

let sample () =
  let m = Mem_usage.info () in
  let g = Gc.quick_stat () in
  let anonymous, file_backed = memory_split () in
  let t = Unix.times () in
  let word = Sys.word_size / 8 in
  {
    resident = m.process_physical_memory;
    private_ = m.process_private_memory;
    swapped = m.process_swapped_memory;
    anonymous = known anonymous;
    file_backed = known file_backed;
    heap = g.heap_words * word;
    top_heap = g.top_heap_words * word;
    stacks = g.live_stacks_words * word;
    minor_collections = g.minor_collections;
    major_collections = g.major_collections;
    cpu_seconds = t.tms_utime +. t.tms_stime;
  }

let bytes words = words * (Sys.word_size / 8)
let compacted_heap = Atomic.make 0

(* The heap and the memory outside it as the last {!collect_if_grown} left
   them. *)
let collected = Atomic.make (0, 0)

let held () =
  let u = sample () in
  (u.heap, max 0 (Option.value ~default:u.private_ u.anonymous - u.heap))

(* Memory outside the heap as the last {!release} left it. *)
let released_outside = Atomic.make 0

(* The heap and the memory outside it as the previous housekeeping pass
   measured them. *)
let previous_pass = Atomic.make (0, 0)

let release () =
  Gc.compact ();
  trim ();
  Atomic.set compacted_heap (bytes (Gc.quick_stat ()).heap_words);
  let held = held () in
  Atomic.set released_outside (snd held);
  Atomic.set previous_pass held

let collect_if_grown ?(growth = 16 * 1024 * 1024) () =
  let heap, outside = held () and heap0, outside0 = Atomic.get collected in
  if heap > heap0 + growth || outside > outside0 + growth then (
    Gc.full_major ();
    Atomic.set collected (held ()))
  else Atomic.set collected (min heap heap0, min outside outside0)

let max_cooldown = 64

(* Passes the outside trigger still sits out, and how many the next futile
   compaction makes it sit out. *)
let cooldown = Atomic.make (0, 1)

(* Malloc'd buffers a busy process keeps cycling look like emptied pools but no
   compaction frees them, so a compaction that gives back less than half the
   growth makes the trigger sit out twice as many passes as the last one did,
   and one that gives back more ends the backoff. *)
let judge_compaction ~baseline ~before ~after =
  if before - after < (before - baseline) / 2 then (
    let _, next = Atomic.get cooldown in
    Atomic.set cooldown (next, min max_cooldown (2 * next)))
  else Atomic.set cooldown (0, 1)

let cooling () =
  match Atomic.get cooldown with
    | 0, _ -> false
    | n, next ->
        Atomic.set cooldown (n - 1, next);
        true

(* A pass that saw growth leaves collection to the runtime's own pacing, which
   runs while the process allocates. *)
let settled ~free =
  let heap, outside = held () and heap0, outside0 = Atomic.get previous_pass in
  Atomic.set previous_pass (heap, outside);
  heap <= heap0 + (free / 16) && outside <= outside0 + (free / 16)

let compact ~(before : Gc.stat) ~outside =
  let started = Unix.gettimeofday () in
  release ();
  let after = Atomic.get released_outside in
  Log.info
    "compacted the heap from %s to %s (%s live), %s outside it to %s, in %.0f \
     ms"
    (Narrate.size (bytes before.heap_words))
    (Narrate.size (bytes (Gc.quick_stat ()).heap_words))
    (Narrate.size (bytes before.live_words))
    (Narrate.size outside) (Narrate.size after)
    ((Unix.gettimeofday () -. started) *. 1000.);
  after

(* The baseline starts at 0, so a process's first call compacts once: one set
   on first use could be taken at a start-up peak and never fire. That first
   compaction is not judged, its growth being everything outside the heap. *)
let release_if_fragmented ?(free = 16 * 1024 * 1024) () =
  if settled ~free then collect_if_grown ();
  let before = Gc.quick_stat () in
  if bytes before.free_words > free then
    ignore (compact ~before ~outside:(snd (held ())))
  else (
    trim ();
    let outside = snd (held ()) and baseline = Atomic.get released_outside in
    if outside > baseline + free && not (cooling ()) then (
      let after = compact ~before ~outside in
      if baseline > 0 then judge_compaction ~baseline ~before:outside ~after)
    else Atomic.set released_outside (min baseline outside))

let release_growth = Atomic.make (64 * 1024 * 1024)
let set_release_growth bytes = Atomic.set release_growth bytes

let compact_if_grown () =
  if
    bytes (Gc.quick_stat ()).heap_words
    > Atomic.get compacted_heap + Atomic.get release_growth
  then release ()
