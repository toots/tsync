# Durable queue and crash immunity — OCaml implementation notes

Companion to [../../algorithms/durable-queue.md](../../algorithms/durable-queue.md). Not normative.
Finding numbers refer to [the 2026-10-01 review](../../review/2026-10-01-rewrite.md).

## Spec → code

| Spec | Code |
|---|---|
| Primitives (§3.2) | `Fs.durable_replace`, `Fs.replace`, `Fs.create_if_absent`, `Fs.create_if_absent_locked`, `Fs.mkdir_p`, `Fs.append_durable`, `Fs.release`, `Fs.fsync_dir` (`lib/core/fs.ml`) |
| Log, record, id grammar (§4.1) | `Dqueue.Records` (`open_`, `create`, `read`, `update`, `replace`, `complete`, `list`), `Dqueue.valid_id`, `Dqueue.submission_id` (`lib/core/dqueue.ml`) |
| Set aside or discarded, R6 | `'job Dqueue.kind.undecodable` says which; `Records.set_aside`, `Records.set_aside_records`, `Records.discard`, `Dqueue.discard_file` (also what `Sync_state` discards with); a record that cannot be read stays in place and is retried (`decode_record`, `` `Unreadable ``) |
| Submission, hold, release order (§4.2) | `Records.create`, `Records.create_held`, `Records.hold`, `Records.is_held`; `Dqueue.rescan` skips a held record and every later one of the same pid |
| `post`, `adopt`, `update`, `complete` (§4.3) | `Dqueue.post`, `adopt`, `Records.update`, `Records.complete` |
| Ordered and keyed queues (§4.5) | `Dqueue.create ~ordered`; `ordered_worker`, `keyed_worker`, coalescing in `take` |
| Outcomes (§4.6) | `run_one`, `failed`; `Rt.Cancelled` completes, `Stop.Stopping` leaves the record, `Fail.retryable` decides retry or park; `Dqueue.backoff` |
| Parking, re-arm (§4.7) | `Dqueue.parked`, `Dqueue.rearm`, `rearm_interval`; `Engine.rearm` (the upload queue and `Composite.rearm`) from the owner's `housekeeping` (`lib/owner/owner.ml`) and from the retry request |
| Urgent ids, yielding (§4.1, §4.6) | `Dqueue.urgent_id`, `Dqueue.overtaken`, the exception `Dqueue.Yield` |
| Settle, pause (§4.8) | `Dqueue.settle`, `settle_timeout`, `pause`, `resume`; `Engine.drain`, `Composite.settle` |
| Job kind | `'job Dqueue.kind` (`decode`, `encode`, `key`, `note`, `accepts`) |
| The logs of a domain | the upload records with their keyed `uploads` queue, and the local intents, a log with no queue (`lib/sync/local_ops.ml`); one copy log per replica or backfill (`lib/store/composite.ml`), pending discards (`lib/store/discards.ml`) |
| Start and recovery | `Engine.start`: `recover`, `Cycle.recover_local`, `Dqueue.start`, `Dqueue.rescan` |
| Bulk publisher (§7.3) | `Bulk.upload_file`, `install`, `await` (`lib/sync/bulk.ml`), over `Local_ops.install`: the chunks, then the manifest installed with its before-value under the metadata lock; the run waits for the commit of its keys |
| Non-owner submitter | `Composite.create ~owner:false`: `submit` creates the record and calls `poke` |
| Tests | `tests/unit/dqueue_test`, `dqueue_urgent_test`, `dqueue_raise_test`, `tests/sync/cycle_test` (a restarted owner), `tests/gc/queued_test` |

## Departures from the spec

- **Every record is loaded.** `post` and `rescan` take each record into memory; nothing stays on disk
  past a window (§4.4 leaves this to the implementation). Membership is hashed and the ordered run order
  is a set, so adopting a backlog is linear and a rescan costs one lookup per record on disk (finding 90).
  Keyed keys in backoff wait in a set sorted by deadline, so a pick never walks them.
- **A keyed queue retries UNEXPLAINED at the tail** (`failed`), as failure-model §7.1 asks; the outcome
  table of §4.6 lists it as non-retryable.
- **`settle` polls.** It samples the queue every 50 ms instead of waiting on a condition; a
  cancellation ends it.
- **Bytes sent are progress for every queue of the process** (`Dqueue.sent_bytes`), so a queue stuck
  beside one that is sending is reported once the other pauses. Bytes of a chunk being read for a
  copy are not counted; the read is progress once it ends.
- **A first write's body is not fsynced before its staged manifest names it** (finding 20, rule R2).
- **A failed local half is not rolled back** (finding 108): `delete` drops the staged edit before the
  mirror removal, and an I/O error in between leaves the old content visible.

## Learnings

- Only `Stop.Stopping` ends a worker. A read error on a record (`EMFILE`, `EIO`) is an outcome like any
  other: the ordered worker backs off at the head, the keyed worker requeues the key (finding 8).
- Under a stop, `settle` returns once no job is running, and a worker takes no other: the running job
  finishes within the grace `Engine.drain` gives it, and the next record is not started (finding 123).
- A keyed slot is finished exactly once, in a `Fun.protect`, on every path out of a run
  (pitfall C-7.10).
- A descriptor that holds a record's lock is the caller's only once the lock is taken: `Records.hold`
  closes it on every failure (pitfall C-7.10).
- A retried record is superseded when a newer job for its key arrived meanwhile; its record is completed
  then, and a record left behind is adopted again by the next rescan.
- `Records.update` never resurrects a record completed meanwhile; both run under the record's mutex.
