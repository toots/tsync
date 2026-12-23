# 04 — Checkout: local formats and the file-operation interface — OCaml implementation notes

Companion to [../04-checkout-cache.md](../04-checkout-cache.md). Not normative. Related notes:
[data-model/local-cache.md](data-model/local-cache.md),
[algorithms/read-path-and-cache.md](algorithms/read-path-and-cache.md),
[algorithms/durable-queue.md](algorithms/durable-queue.md), [memory.md](memory.md).

## Code map

`Local_ops`, `Uploads`, `Cycle` and `Engine` below are layers of the one functor `Engine.Make`
([03-journal-sync.md](03-journal-sync.md)); `Mirror`, `Staged`, `Cache` and `Identity` are
`lib/checkout`.

| Spec concept | Code |
|---|---|
| Layout, escaping, internal leaves (§2.1) | `Local_name.path`, `Mirror.path`, `Staged.manifest_path` / `body_path` / `whole_path`, `Cache.whole_path`; `Names.escape`, `escape_path`, `is_internal_local`, `is_temp_name` |
| `per`, group, group key (§2.2) | `Cache.per`, `group_of`, `groups`, `group_index`, `group_key` |
| File entry, own marker (§2.3) | `Mirror`: `file`, `manifest`, `write_file`, `remove_file`, `move_file`, `is_own` |
| File-id marker and index | `Mirror`: `file_id`, `ensure_file_id`, `path_of_file_id`, `load_file_ids`, `save_file_ids`, `await_file_ids`, `backfill_file_ids` |
| Pull marker, view hold | `Engine`: `pulled_at`, `view_hold`, `hold_views` |
| Folder entry, folder-id index (§2.4, §4.9) | `Mirror`: `folder_id`, `record_folder`, `mkdir_without_id`, `remove_folder`, `move_folder`, `lookup_id_removed`, `key_of_id`, `whereabouts`, `forget_subtree`, `rebuild_index`, `sweep_removed_records` |
| Staged manifest (§2.5) | `Staged`: `encode`, `decode`, `read`, `write`, `remove`, `move`, `fold`, `edits`, `set_aside_path` |
| Staged bodies (§2.6) | `Staged`: `new_body_id`, `open_body`, `read_body`, `write_body_at`, `body_size`, `body_links` |
| Cache files (§2.7) | `Cache`: `ensure_whole`, `read_piece`, `verified_member`, `pin`, `unpin`, `evict`, `adopt_body`, `sweep_at_start`, `enforce_cap` |
| Upload records, local intents (§2.8) | `Local_ops.upload`, `upload_kind`, `encode_intent`, `decode_intent`; the logs are `Dqueue.Records` (`upload_log`, `intents`) |
| File-operation interface (§3.4) | `Engine_intf.S`, implemented by `Local_ops.Make` |
| Metadata lock, key locks, edit generation (§3.2) | `Local_ops`: `with_meta`, `with_key`, `with_keys`, `generation`, `bump`, over `Keyed_locks` |
| Read handles, retention (§3.3) | `Local_ops`: `open_read`, `read`, `close_read`, `retain`, `release`, `end_lineage`, `move_handles` |
| Resolution (§4.2) | `Local_ops.resolve` |
| Staged writes (§4.3) | `Local_ops`: `begin_change`, `staged_for`, `ensure_group`, `write`, `truncate`, `create`, `write_whole`, `write_edit`, `release_unnamed`, `read_staged` |
| Sync and close (§4.4) | `Local_ops.sync`, `close`; the before-value is made durable by `Sync_state.harden`, the record is posted by `post_put` |
| Namespace operations (§4.5) | `Local_ops`: `delete`, `mkdir`, `rmdir`, `remove_tree`, `rename`, `symlink`; the sequence is `namespace_op` (intent, local half, feed line); the local halves are `delete_held`, `rmdir_held`, `remove_tree_held`, `move_file_held`, `rename_local`, which record before-values (`begin_change`, `note_folder`) and drop those returned to (`settle`, `settle_folder`); completing an intent is `redo` |
| Upload (§4.6) | `Uploads.run_upload`; `Engine.revert`, over `Local_ops.install` |
| Promotion, hand-over to the cache (§4.7–4.8) | `Local_ops.promote`, `promote_held`, `Cache.adopt_body`; called by `Cycle.won` and `recover_local` |
| Full tree: arrival by state (§3.5) | `Cycle.arrive_by_state`; `Engine.resync` rebuilds the folder-id index after one |
| Lazy tree: pull (§3.5) | `Engine`: `pull`, `refresh_file`; `Cycle.pull_folder` |
| Stat, availability (§3.6) | `Local_ops.stat`, `availability`; `Cache.availability`, `Cache.resident` |
| Owner start (§4.10) | `Engine.start`: `recover` (steps 2, 3, 6 and 9), which calls `Cycle.recover_local` (steps 4, 5 and 7) |
| Maintenance (§4.11) | `Engine`: `trim_cache`, `prune_applied`, `daily_maintenance`; `Export.sweep_records` |

## Departures from the spec

- **Mirror entries are read, not mapped.** `Mirror.file` reads the entry into a string and decodes
  it (`Manifest.decode`); §2.3 recommends a read-only mapping.
- **No `STEP_DEADLINE`.** The fetch of inherited bytes that `write` makes under the key lock
  (`member_bytes`, `Cache.verified_member`) is bounded only by the store's own deadlines and
  retries. The one deadline in this layer is `Cache.read_deadline`.
- **Promotion ends the lineage.** `promote` calls `end_lineage` before it removes the staged
  manifest, so a handle open across a promotion keeps reading the edit as it was, and holds its
  bodies until it closes. A later write is not visible through that handle (§3.3).
- **A write's manifest is not durable.** `write_edit` replaces the staged manifest without a
  directory fsync when no body goes away; the bodies and the manifest become durable at `sync`
  and `close` (review finding 20).
- **`create` takes the key lock only**, so it can race a `mkdir` of the same name (review finding
  120).
- **A local half that fails after discarding state is abandoned** as it stands, and
  `namespace_op` removes its intent without completing it (review finding 108). A reader that resolved a whole body can lose it to the split of a first write (review
  finding 109).
- **Owner start lists every cache shard** before it serves (`Cache.sweep_at_start`, review finding
  88); dead temporaries are swept behind the start.
- **The cache cap** runs on housekeeping passes but does not count growth between them (review
  finding 34), and counts an in-flight fetch's
  temporary as a body (review finding 135). An eviction can be undone by a fetch in flight (review
  finding 134).
- **Prefetch** is spawned per sequential read for the current and the next group, uncapped per
  handle, and recomputes the file's groups each time (review findings 35 and 80).

## Learnings

- **The upload's result is a constructor argument.** `Staged.state = Owed | Uploaded of
  Manifest.t`: an Uploaded edit always carries the manifest its upload built, and every mutation
  in `Local_ops` writes `state = Owed`.
- **Any file of the staged tree that decodes is an edit, whatever its name**; `Staged.fold`
  yields the rest as `` `Bad ``, each with the file it stood for (`stood_for`). The set-aside prefix is an internal leaf, so no user name escapes
  to it (A-1.9). `Engine.recover` reads a bad manifest's bytes before renaming it: its bodies are
  named from those bytes.
- **`with_meta` is reentrant by holder identity** (`Rt.self`, `Rt.same`), so a request handler
  resolves a reference and acts on it in one hold (`Engine_intf.S.atomically`). A wait or a hold
  longer than 2 s is logged in one line naming the place that asked for the lock (A-2.5).
- **Lock order is in the helpers.** `with_keys` sorts and deduplicates its paths, and namespace
  operations take `with_key` inside `with_meta`. `Keyed_locks` drops the entry of a key nobody holds, waits
  for or ever bumped, so a walk locking every path leaves nothing behind.
- **Body release is reference-counted against ended lineages.** `end_lineage` freezes every open
  handle of a path and counts its bodies in `body_refs`, in one hold of `handles_m`;
  `release_body` on a counted body records it in `deferred_release`, and `close_read` releases it
  when the count reaches zero.
- **Bodies made for an edit are released if the edit is never written.** `with_new_bodies`
  collects the bodies its function registers and, on an exception, releases those the staged
  manifest on disk does not name (C-7.10).
- **Bodies before manifest before release.** `write_edit` fsyncs the bodies, replaces the manifest
  durably, then releases the bodies the new manifest does not name; `promote` hands bodies to the cache, writes the
  mirror entry, removes the staged manifest, and releases bodies last.
- **`close` posts only after a write.** `write`, `truncate` and `create` mark the path in `dirty`;
  a close without a write since the last one posts nothing.
- **The upload is recorded on an unchanged generation.** `run_upload` reads the edit and its
  generation under the key lock, uploads chunks without it, and under the lock again fails
  `Rt.Cancelled` if the generation moved or the job was cancelled; otherwise it writes the edit
  as `Uploaded`.
- **The file-id index is a state machine**: `Unbuilt | Building | Ready | Saved`, the last two
  holding a `Fid_index.t` (the mapped base file and a table of changes, `None` for an id that
  went). Marker changes made during a build are queued and applied when it completes; the first
  change after a base file was saved removes it; a failed build returns to `Unbuilt` (A-11.19).
  A rewrite runs under the index's mutex, so a change made meanwhile waits for it.
- **A bulk pass writes without a fsync each.** `Mirror` writes take `~durable:false`;
  `Cycle.run_arrival` then calls `Fs.syncfs` once on the mirror root, before the before-values,
  the position and the feed lines claim the result: a group commit
  ([durable-queue.md](../algorithms/durable-queue.md) §3). Where `Fs.syncfs` is a barrier
  (`Fs.syncfs_is_barrier`), a non-durable write and the directories it creates are not flushed
  one by one: a crash before the barrier leaves the arrival record, and recovery redoes its
  steps. Elsewhere a non-durable write still fsyncs its data,
  so an entry is never torn (B-1.12, B-8.24).
- **A reader's deadline does not cancel the fetch.** `Cache.within_deadline` runs the work in a
  spawned fiber resolving a promise; the reader waits on the promise with `Rt.with_timeout` and
  fails DEADLINE, and the fetch lands for the next reader.
- **Cache group state is kept only while it says something.** `Cache.using` drops a group's entry
  once nobody uses it and it holds no interval; a generation is never repeated, so a state made
  again is not taken for the one dropped.
- **`await_upload` polls** every 0.1 s until the key has no before-value, the domain is paused, a
  record naming the path is retrying or parked, or no cycle can commit the key (`cycle_failing`,
  `cannot_commit`); a `ponytail:` comment names a per-key signal as the upgrade.
