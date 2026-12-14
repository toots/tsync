(** What this process uses (spec 07 §5.5, the process block): memory split by
    where it lives, the OCaml heap, and CPU time. Anonymous memory is live
    allocation, the OCaml heap plus malloc'd buffers such as bigstrings;
    file-backed memory is the kernel paging mapped files in, reclaimable and not
    the process's to free.

    - [anonymous], [file_backed]: [None] where the system does not say.
    - [heap]: the OCaml major heap.
    - [stacks]: fiber stacks, malloc'd outside the heap, the domains' stack
      caches included. *)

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

val sample : unit -> t

(** Returns the allocator's free memory to the kernel, after a large operation.
*)
val trim : unit -> unit

(** After a large operation: compact the OCaml heap, then {!trim}. Stops every
    domain while it compacts. *)
val release : unit -> unit

(** A full major collection when the heap, or the anonymous memory outside it,
    grew by [growth] (default 16 MiB) since the last one made here. An idle
    process runs no collection of its own, so a burst's garbage, and the bodies
    it holds outside the heap, would stay until the next burst. *)
val collect_if_grown : ?growth:int -> unit -> unit

(** For work that never ends, such as a daemon's background copies; run by one
    caller per process, once a pass. {!collect_if_grown} when the pass saw
    neither the heap nor the memory outside it grow since the previous one (a
    growing process is collected by the runtime's pacing), then {!release} when
    more than [free] bytes (default 16 MiB) of the major heap are free, or when
    the memory outside the heap grew by [free] since the last {!release},
    logging the heap before and after and the time taken; else {!trim}. A
    compaction on growth outside the heap that gives back less than half of it
    makes that trigger sit out its next 1, 2, 4, up to 64 passes over it. Pools
    a collection empties stay mapped and uncounted until a compaction, as does
    the free space of pools holding a burst's scattered survivors. *)
val release_if_fragmented : ?free:int -> unit -> unit

(** The growth {!compact_if_grown} allows: 64 MiB unless the host set it
    (android §4.1 item 7). *)
val set_release_growth : int -> unit

(** {!release} when the heap grew past the release growth since the last
    {!release}, else nothing: cheap enough to follow every request. *)
val compact_if_grown : unit -> unit
