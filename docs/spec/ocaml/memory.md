# Bodies, mapping and memory — OCaml implementation notes

Measured on a copy of a real domain: 305,754 store objects, 258,440 file manifests, 1.2 GB of
manifests. Not normative: the spec only asks that
bodies move as off-heap buffers ([01 §10](../01-core.md#10-http-request-discipline)), that data
which may change under a reader is never mapped ([01 §12](../01-core.md#12-reading-data-that-may-change-under-the-reader)),
and that each process reports its memory ([07 §5.5](../07-daemon-cli.md#55-tsync-status)).

## M.1 Bodies are bigstrings, end to end

- `Tsync_core.Bigstring.t` (a `char` `Bigarray.Array1`) is the type of every data body: store
  contract, HTTP client and server, cache and staged reads and writes, the file operations, FUSE
  buffers, ZIP members. A `string` body is copied at every hop and lives on the OCaml heap, where the
  collector scans and moves it; a bigstring is allocated once, outside the heap.
- Small metadata (manifests, folder markers, anchors, log entries, cursors, JSON) stays a
  `string`, converted where it leaves the store. `Manifest.of_body` checks the magic on the
  bigstring and converts only a real manifest. The composite's copy job (`sync`) never decodes a
  chunk: a body under a chunk key (`Key.chunk_of`) names nothing, is hashed in place
  (`sound_chunk`) and put; only a body under another key goes to `Manifest.of_body`.
- Views, not copies: `Bigstring.sub` shares memory. A FUSE write hands the kernel's buffer to the
  file operations as a view (the worker waits for the scheduler, so the buffer outlives the call);
  a read blits into the kernel's buffer with `Bigarray.Array1.blit`. Bulk frames decode into views
  of the answer.
- Copies to and from `bytes`, and comparison, are one C call each (`memcpy`, `memcmp` in
  `sys_stubs.c`), not a loop over characters.
- Sockets read and write bigstrings directly: `Unix.read_bigarray` / `single_write_bigarray`
  (OCaml ≥ 5.2), `Ssl.read_into_bigarray` / `write_bigarray`. ocaml-tls works on strings, so the
  native TLS path copies once per record; OpenSSL does not.

## M.2 mmap: only data that cannot change under the mapping

- The local store maps the objects it reads (`Fs.map_fd`): they are replaced by rename and never
  modified in place, so a mapping stays valid even if the file is deleted, and a range read is a
  view of the mapping with no read at all.
- A store root on a network filesystem is read with positioned reads instead
  (`Fs.read_fd_bigstring`): an NFS or SMB server can fault a mapped page (`SIGBUS`), which a
  positioned read turns into an error. `Fs.is_network_fs` asks `statfs` at every read and is never
  cached, so a store opened before its mount is not taken for a local one.
- Never mapped: user files (import, rsync sources), staged group bodies (they change size under a
  reader), cache bodies and whole staged bodies read per kernel request (one `mmap` per 128 KiB
  read costs more than the `pread` it saves; the page cache serves both), and anything on Windows,
  which refuses to replace or unlink a file a live mapping still holds.
- Measured: a full rebuild reading 258k manifests through mappings kept file-backed resident memory
  at 3–4 MiB throughout. Mappings of small objects are released as the collector finalizes their
  bigarrays, and their pages are the kernel's to reclaim; the owner held about 800 mappings, far
  from `vm.max_map_count`.

- **The path of a copied chunk stays file-backed end to end** (audited 2026-10-01): the local store
  maps it, the composite's copy job hands it unchanged to the copy's `put`, the GCS driver sends it
  as the `uploadType=media` body, the HTTP client writes it after the headers, and OpenSSL encrypts
  from the mapping (`Ssl.write_bigarray`). ocaml-tls takes strings, so its transport converts one
  16 KiB record at a time, never the whole body.
- **The collector does not count a mapping's size.** `Unix.map_file` allocates a small custom
  block, so a mapping is unmapped only when a major collection finalizes it, and a daemon that
  allocates little (an owner copying for hours to a throttled replica) piles them up: jelly's Files
  owner held 87 MiB of mapped chunks. The copy job calls `Fs.drop_mapped_pages` once a chunk is
  sent (`madvise(MADV_DONTNEED)` on mappings only; the mapping is private and never written, so a
  later read pages it back in), and the owner's housekeeping compacts once more than 16 MiB of the major
  heap is free as the last collection counted it, or once the anonymous memory outside the heap
  grew by 16 MiB since the last compaction (`Usage.release_if_fragmented`), logging the heap
  before and after and the time taken. One fiber per process runs it, whatever the domains served.
  A compaction on growth outside the heap that gives back less than half of it makes that trigger
  sit out its next 1, 2, 4, up to 64 passes over it, and one that gives back more ends the backoff:
  a busy owner's malloc'd buffers grow memory outside the heap as emptied pools do, but only
  `malloc_trim` returns them, and `Gc.compact` runs three full major cycles, all domains stopped,
  before compacting. The full collection before it runs only on a pass that saw neither the heap nor
  the memory outside it grow, the runtime's pacing collecting a process that allocates.
  A collection keeps the pools it empties mapped on the runtime's free list,
  counted neither in the heap nor in its free space, and only a compaction unmaps them: the Files
  owner kept 128 MiB of them after its file-id index rebuild left a 7 MiB heap. A compaction also
  gives back the free space of pools a burst's survivors are scattered over (one block in ten kept of 40 MiB: 41 MiB of
  heap, 4 MiB live). Measuring the free space, not the heap's growth since a compaction, catches it
  however high a compaction during the burst left the heap, and leaves alone a heap that grows with
  live data.
- A ranged read does not drop its mapping, which waits for a major collection (review finding 86);
  the store server's whole reads and the local store's write check do.
- tmpfs pages a process maps count as `RssShmem`, not `RssFile`: a test of mapped memory on `/tmp`
  must read `VmRSS`.

## M.2b Streamed HTTP bodies

- **Uploads already stream** when the body is a mapping: `Client.request` writes a bigstring in 64 KiB slices, paced, and a view of a mapping is a bigstring. A chunk of a whole staged body is a view of its mapping (`Fs.map_range`; positioned reads on a network filesystem or on Windows, M.2), whose pages are dropped once it is sent (`Fs.drop_mapped_pages`), and adoption hashes the whole body through one mapping, dropping its pages after (`Fs.drop_mapped_pages`); a chunk of a group body, which changes in place, is read with `pread` into a buffer of the chunk's length. Measured in the iOS simulator, a 512 MiB write with `await` rose 16 MiB above rest when both read the 8 MiB chunks into new buffers, and under 1 MiB mapped.
- **Downloads go to a file.** An endpoint made with `Client.endpoint ?spill` writes a 2xx body of `spill_min` (256 KiB) or more, announced or once an unannounced one reaches it, to an unlinked temporary file in that directory as it arrives (`Codec.stream_body`), and answers its mapping as `response.body`; smaller and error bodies stay in memory. Each attempt opens its own file, so a redial starts over. The store contract allows a mapped body ([06 §3.1](../06-backends.md#31-general-rules)), so no caller changes, and callers verify chunk digests as they do today. The directory is not the driver's to know: `Domain.create_store` passes `<cache_root>/spill` to `Driver.create ?spill`, which the S3, GCS and http-proxy drivers hand to their endpoints. A temporary is named after its process, so the sweep before the endpoint's first spill removes those a crash left. Windows keeps bodies in memory: an open file cannot be unlinked there.
- **Small replies stay in memory**: markers, manifests, log entries, listings, token mints and `well_known` answers are held whole under the verb's `max_body`.
- **The folder index** ([02 §2.10](../02-remote-model.md#210-folder-index-binary-tsyncidx1)), up to 64 MiB, arrives as a mapping. `Folder_index.decode` answers views into it (`Bigstring.sub`) keyed by stored key with their entity tags, and a body becomes a string only when the walker classifies it; the mapping is dropped when the walk ends. `encode` sums the field lengths first and writes into one bigstring of that size, which `put` sends as is. The heap then holds the decoded children only, never a copy of the index.

## M.3 Measuring: what each number means

`Tsync_core.Usage.sample` is what every process reports in its `stats` process block, and what
`tests/bench/rebuild_mem` samples:

| Field | Source | Meaning |
|---|---|---|
| `privateBytes` | `mem_usage` | resident memory no other process shares: the figure that matters |
| `anonymousBytes` | Linux `RssAnon`, macOS `task_vm_info.internal` | live allocations: the OCaml heap plus malloc'd memory (bigstrings, C stubs, runtime) |
| `fileBackedBytes` | Linux `RssFile`, macOS `task_vm_info.external` | mapped files the kernel pages in; reclaimable, not the process's to free |
| `heapBytes`, `topHeapBytes` | `Gc.quick_stat` | the OCaml major heap now and at its largest; cheap, never walks the heap |
| `stacksBytes` | `Gc.quick_stat` `live_stacks_words` | fiber stacks, malloc'd outside the heap, the per-domain stack caches included |

`anonymous − heap` is memory outside the OCaml heap. A high `topHeapBytes` with many major
collections and little retained heap is a garbage storm, not a leak.

## M.4 Rebuild findings (258,440 manifests)

| Change | Peak private | After compaction | Heap after compaction | Time |
|---|---|---|---|---|
| unbounded prefetch in `fold_tree` (as first written) | ≈ 1.8 GB (rehearsal owner) | — | — | ≈ 4 min |
| bounded lookahead | 887 MiB | 690 MiB | 81 MiB | 206 s |
| + one-pass batching of the rebuild's diffs | 667 MiB | 528 MiB | 80 MiB | 174 s |
| + `MALLOC_ARENA_MAX=2` | 522 MiB | 325 MiB | 80 MiB | 172 s |
| default allocator, `malloc_trim` after compaction | 765 MiB | 155 MiB | 81 MiB | 172 s |

- **Prefetch must be bounded by position, not by concurrency.** A semaphore bounded the fetches in
  flight, but not the finished listings waiting to be visited; on a wide tree every listing, with
  its manifest bodies, waited in memory. The walk (`fold_tree` in `lib/remote/tree.ml`) keeps an
  explicit stack and fetches only the next `width` folders in visit order.
- **No `List.filteri` batching.** Splitting a 258k-element list into batches of 64 by filtering the
  remainder for each batch was quadratic; its garbage drove the heap past 1.6 GB and 700 major
  collections. Batch in one pass.
- **Freed memory stays with glibc until trimmed.** With the heap back to 80 MiB, 450 MiB of
  anonymous memory stayed resident under the default allocator, 245 MiB with two arenas: freed
  blocks held in per-thread arenas (OCaml 5 mallocs large blocks individually, and the scheduler
  runs on several domains). `malloc_trim(0)` after compaction returned 564 MiB at once, leaving
  155 MiB private for an 81 MiB heap: retention, not live data. Every owner job ends
  with `Usage.release`: `Gc.compact`, then `Usage.trim` (`malloc_trim` on Linux,
  `malloc_zone_pressure_relief` on macOS); the owner also trims at every housekeeping pass.
- **The major heap is not given back without compaction.** OCaml 5 keeps freed major-heap pools for
  reuse and returns them only on `Gc.compact`, which never runs on its own. Jelly's Files owner held
  1.1 GB resident (heap 750 MiB, peak 1.85 GB) for hours after two `data-integrity` walks of 16k
  folders; a long-lived owner pays for each large job until something compacts. Measured on an
  owner importing 20,000 small files (22 MiB before): 125 and 361 MiB resident after the job in two
  runs without the release, 85 and 81 MiB with it.
- **An idle process collects nothing.** The major collector advances with allocation, so what a
  burst leaves unreferenced stays, bodies outside the heap included, and `free_words` is as old
  as the last collection. Housekeeping (`Usage.release_if_fragmented`) first runs a full major
  collection when the heap or the anonymous memory outside it grew by 16 MiB since the last one
  it ran. A store server after 24 puts of 8 MiB: 65 to 72 MiB private before its housekeeping,
  26 to 28 after (`tests/bench/server_mem`, which holds 8 MiB of its own).
- Peaks vary by about 100 MiB between identical runs with scheduling; compare retained figures.

## M.5 A memory-capped host

An iOS File Provider extension is killed past 20 MB of `phys_footprint`, the dirty memory iOS
charges to the process; clean pages of a mapped file are not counted. The host's bounds
([android §4.1](../frontends/android.md#41-what-the-host-provides) item 7) and its `OCAMLRUNPARAM`
set the core for it:

| Bound | Desktop default | Capped host | Why |
|---|---|---|---|
| executors (`Rt.configure ~workers`) | 2 to 8 domains | 1 | each domain costs about 0.65 MiB, and eight multiplied the peak of a large write |
| may-block in flight (`~max_blocking`) | 256 | 4 | a slot's helper thread exits once unused, down to one per domain; each live one costs about 200 KiB (a 128 KiB OCaml stack, a 32 KiB record, its pthread stack) |
| release growth (`Usage.set_release_growth`) | not checked: housekeeping compacts on free space | 1 MiB | OCaml keeps freed major-heap pools until it compacts |
| minor heap (`OCAMLRUNPARAM=s=32k`) | 256k words (2 MiB) | 32k words (256 KiB) | resident from the first allocation |

A slot is held only while a fiber's code runs, not while it waits on the scheduler, so fibers
waiting on each other cannot exhaust it; a call stalled in the kernel holds one, and 01 §6.5 keeps
deadlines, stop and `ping` independent of them.

Measured in the iOS simulator on the owner through the bridge, three tsync domains in one process,
local stores, after a 5,000-entry listing, a 512 MiB write and its read, whole bodies mapped (M.2b),
two runs each:

| | Idle | Write peak | Threads |
|---|---|---|---|
| no bounds | 43.3–46.2 MiB | 36.9–42.6 MiB | 44 |
| 1 worker, 4 may-block, 1 MiB release growth, `s=32k` | 17.2 MiB | 16.8–16.9 MiB | 10 |

A `list_dir` page decodes only the manifests it serves (08 §3.7): over the 5,000 entries in pages
of 1,000 the listing peaked at 18.2–20.3 MiB against 18.6–20.9 decoding the whole folder per page,
three alternating runs each; the difference grows with the folder's width.

A process that does nothing costs 8.6 MiB in the simulator and 0.9 MiB natively on macOS; the
simulator's share is not a device's.
