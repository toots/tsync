# The Android frontend

Scope: the core side of tsync on Android: the `android` frontend, the owner embedded in a host
process, how its lazy tree stays fresh and keeps answering while the store does not, the bridge the
host calls, and the desktop command group. The application built on it (DocumentsProvider, user
interface, share target, camera backup, packaging) is [android-app.md](android-app.md).

Rules shared by every frontend are owned elsewhere and only referenced here:
- the frontend contract, item references, the item row, the actions and the shared request handler:
  [the frontend contract](../08-frontends.md);
- the process model, the ownership lock and one-shot commands: [daemon and CLI](../07-daemon-cli.md);
- the lazy tree and what a pull does: [04 §3.5](../04-checkout-cache.md#35-the-local-tree-full-and-lazy);
- the cycle, pushes and recovery: [publication](../algorithms/publication.md);
- durability of local writes: [durable queue](../algorithms/durable-queue.md);
- failure kinds, codes and deadlines: [failure model](../algorithms/failure-model.md);
- trust boundaries, TLS and secrets: [security model](../algorithms/security-model.md);
- conflicts: [conflict resolution](../algorithms/conflict-resolution.md).

---

## 1. Problem

Android kills and freezes processes at will, caps foreground-service time, and reaps executed
children. A long-lived daemon is the wrong shape there. The core is therefore a library the host
process loads, and three things follow:

1. **The host process is the owner.** There is no supervisor and no socket; requests arrive by direct
   call from threads the platform owns.
2. **No full mirror.** A process that may die at any moment cannot keep a mirror of the whole
   domain at the main's head. The owner keeps a lazy tree: it reads a folder from the main when it is
   asked for, and runs no background cycle (§3.2).
3. **A phone is often offline, or on a link that does not answer.** What was already seen and what is
   already cached MUST keep working without the store, and say that it may be out of date.

## 2. Ownership and process model

- **The host process owns the domains it boots.** Booting a domain takes its ownership lock
  ([07 §2.3](../07-daemon-cli.md#23-the-ownership-lock)) with role `app` and no socket, and holds it
  for the life of the process; process death releases it. Only this process changes a booted
  domain's local state.
- There is no stop and no drain. Process death is a crash-stop; the next boot recovers
  ([07 §3.6](../07-daemon-cli.md#36-embedded-host-android)).
- Any number of booted domains per process, each booted by name when the host first needs it
  (§3.1). Every booted domain has its own owner; the process's uplink admission is shared by all of
  them ([uplink-governor.md](../algorithms/uplink-governor.md)), as in any process serving several
  domains.
- The frontend's descriptor ([08 §2.1](../08-frontends.md#21-frontend-descriptor)): presenting,
  per-domain, serving `Commands` (`tsync start` refuses it), tree `Pulled` (`tsync sync` refuses it),
  availability as the core computes it.
- The desktop command group (§7) is owner-class
  ([07 §2.5](../07-daemon-cli.md#25-one-shot-commands)): each invocation takes ownership for its own
  duration. An `app` holder serves no socket, so a command meeting one is refused, naming the holder.

## 3. What the owner runs

### 3.1 Boot

Boot is per domain and idempotent within a process: concurrent callers for one domain wait for the
first, and domains boot independently. A domain once booted stays booted until the process dies.
Steps 1 and 3's scheduler are the process's and happen at the first boot only.

1. Install the log sink and the notice sink (§4), before anything that can fail.
2. Load and validate the config; at the first boot, apply its TLS settings; take the domain's
   ownership lock; build the domain over the lazy tree.
3. Start the scheduler on a thread of its own
   ([07 §3.7](../07-daemon-cli.md#37-event-loop-hosting)), run local recovery
   ([04 §4.10](../04-checkout-cache.md#410-owner-start-local-recovery)), start the upload queue,
   and report ready. Callers wait up to here: none of it reads a store, and a request answered
   before recovery would see local state a crash left half-applied. The in-flight record needs the
   store: it is recovered before the first pull or push that reaches the main
   ([publication §4.8](../algorithms/publication.md#48-crash-recovery)).
4. In the background: resume deferred replica and backfill work left by earlier processes
   ([replication.md](../algorithms/replication.md)); start the maintenance schedule, the same list
   every owner runs ([07 §6](../07-daemon-cli.md#6-maintenance)).

- A failure in steps 1–3 is answered to the caller as text, the lock released, and a later boot may
  succeed. A lock held by another process is such a failure, naming the holder. One domain failing
  to boot leaves the others as they are.
- A booted domain does not pick up a config changed after its boot: it serves the config it booted
  with until the process dies. A domain booted later reads the config as it is then.
- If the scheduler itself dies the process exits
  ([07 §3.7](../07-daemon-cli.md#37-event-loop-hosting)); the host is restarted by the platform at
  its next use, and boots again.

### 3.2 Freshness without a background cycle

The owner runs no background cycle: nothing fetches on the cursor or on a timer. What it knows of
the main comes from two places, both specified by the lazy tree
([04 §3.5](../04-checkout-cache.md#35-the-local-tree-full-and-lazy)):

- **pulls**: a pull brings one folder's view to the head and merges it with this client's pending
  commands on that folder. Each folder held has its own position
  ([publication §4.11](../algorithms/publication.md#411-the-lazy-tree));
- **the pulls that precede each push**: every folder holding a pending command, and each of its
  ancestors, is pulled to the head first. The other folders are not touched.

**When the owner pushes.** The owner runs the cycle of
[publication §4](../algorithms/publication.md#4-the-algorithm) only to push: the cycle's wait ends
when the pending set has held a pushable command for `BATCH_DELAY`, and at once for a request that
asks (a `write` with `await`). It never ends on the cursor or on `SWEEP`. A pending file command
becomes pushable when its upload completes.

A completed pull stamps the folder
([04 §2.3](../04-checkout-cache.md#23-mirror-entries-and-markers)); a folder is **fresh** when this
process completed a pull of it less than `pull_freshness` ago, measured on the monotonic clock.

**When the owner pulls.**
1. A child listing (`list_dir`) pulls the folder first unless it is fresh. A request carrying
   `after` never pulls: it continues the view its first page was answered from, however long ago,
   so a listing is never re-read under its own pages. A caller MAY say
   `"pull":"now"` (pull even when fresh: a user's refresh gesture), `"pull":"never"` (answer the
   mirror) or `"pull":"background"` (start the pull unless the folder is fresh and answer the last
   view at once, `outdated` unless fresh; a folder never pulled still waits for its pull): a caller
   with a deadline of its own, such as a platform's autofill, answers in time and the next request
   sees what the pull brought.
2. A mutation that names a child by name (`create`, `mkdir`, `write` by parent and name, `symlink`,
   the destination of a `rename`) pulls the destination folder first unless it is fresh, so that an
   existence check sees what peers committed.
3. Opening a file (the bridge's `open`, `ensure_cached`, `fetch_range`) first pulls the file's
   folder unless it is fresh. With the folder's position recent this costs the entries committed
   since, not a listing. The open then serves what its reference resolves to, and answers
   `not_found` when that is nothing.
4. `restore` of a folder pulls each folder of the subtree as it walks, so the subtree restored is the
   one the store holds. `rmdir` pulls the same way before it removes anything, and fails, removing
   nothing, when a folder of the subtree cannot be read: a removal of the folder alone would leave
   on the main what it held, which every other client then puts back
   ([conflict-resolution.md](../algorithms/conflict-resolution.md) R1). `evict` walks the mirror only.

Concurrent pulls of one folder share one store read. `stat` never pulls: it answers from the mirror.
A pull reads the log after the folder's position in pages of at most `pull_page` entries and merges
each page as an arrival before reading the next: what a pull holds is bounded by a page, however far
behind the folder is.

**Refresh passes.** A `refresh` request starts a pass and is answered when the pass ends or
after `refresh_patience`, whichever comes first; a pass still running then goes on in the
background. The answer is `{}`, with `pass` when the pass ended in time: `held`, the number of held
folders; `covered`, those it brought to the head; `merged`, those whose view changed; `entries`,
the log entries it read; and `end`, how it ended: `head`, `stopped` (the breaker, below), `pruned`,
`unreadable` when it met an entry no reader can follow that the tree head has passed, and so read
each folder by state ([publication §4.3](../algorithms/publication.md)), leaving out a folder the pass's own pages removed or moved and stopping when the breaker opens, `fresh` when every held folder was fresh and no pass ran, or `failed`, with the reason as `error`. A host shows it in its diagnostics; nothing
acts on it. A host that suspends its process once no request is pending (iOS) so keeps it running
for the pass a change enumeration starts. A pass runs when a **held** folder (one with a pull
marker, [04 §2.3](../04-checkout-cache.md#23-mirror-entries-and-markers)) is not fresh, and brings
every held folder to the head, fresh ones too: its record stands for each folder pulled before it.
Its store reads do not grow with how many folders are held, and it writes only the folders it merges
and one record:

1. Read the log once, in pages of `pull_page` entries, from the oldest position among those folders
   to the head.
2. Merge each page into each of those folders its entries concern, taking only the entries after the
   folder's position, as a pull would. A folder no entry concerns has the same view at the head as
   at its position: it is not merged.
3. At the end, every folder the pass covered stands at the head and is stamped fresh. No file is
   written per folder for it: the pass writes the pass record
   ([04 §2.3](../04-checkout-cache.md#23-mirror-entries-and-markers)), with no sync barrier, and a
   folder it merged has its position written by the merge. A lost record costs the next pass a
   longer read, never a wrong view.
4. A folder whose position the log no longer holds is pulled by state, on its own, after the read.

**What a pass reads.** A process keeps its held folders in memory: each one's path, folder id,
position and pull-marker time. It learns them from one walk of the mirror at its first pass, and
every marker or position it writes updates the list. A folder moved or removed in the mirror drops
the whole list, and the next pass walks again. A folder moved during the walk starts the walk over;
a third walk that one lands in fails the pass `local`, and the next refresh walks again. The files stay the record: the list is never written,
so a process that starts walks once.

A `refresh` made while a pass runs waits for the pass after it, one for every refresh made meanwhile, so it reads what landed after the running pass read the log. A pass ends early when the store's health breaker
opens; a process that dies mid-pass loses nothing, since the next pass reads from the positions
written. Each merge sends its notices as any pull does.

**The listing says how fresh it is.** On a pulled tree a `list_dir` reply carries `pulledAt` (epoch
seconds of the pull its rows reflect; absent for a folder never pulled) and `outdated: true` when the
rows do not come from a pull made for this request or within `pull_freshness`. It carries
`offline: true` when the owner holds the store unreachable: the health breaker is open, or the last
store request ended `unreachable` and no pull has completed since. A listing `outdated` and not
`offline` is one whose pull had not completed when it was answered: the store is reachable, and a
host does not show it as offline. A page asked with
`after` carries the flags of the view it continues: `outdated` only when this process never
completed a pull of the folder, `offline` as the owner holds the store now. A client takes a listing's flags from its first page.

**Notices.** After a pull that changed a folder's children, after the first completed pull of a
folder it answered `outdated`, whether or not its children differ, after a pull that ended
`unreachable` of a folder it answered `outdated` and not `offline` meanwhile, and after every mutation it
performs, the owner sends the host a `changed` notice naming each folder concerned (§4.2). The host
tells the platform; the owner does not track what the platform displays.

Clashes between this client's pending changes and what peers committed are settled by those
merges, at a pull and at the arrival before a push
([conflict resolution §4](../algorithms/conflict-resolution.md#4-enacting-a-merge)). A push never
meets one.

### 3.3 Working without the store

Offline is normal. A request MUST NOT wait on a silent store for longer than the patience below
when the mirror or the cache can answer it.

**Listings: answer the last view, then catch up.**
- A folder pulled less than `view_max_age` ago, by its pull marker: the listing waits for its pull at most
  `pull_patience`. If the pull has not completed by then, or the store's health breaker
  ([01](../01-core.md)) is open, it answers the mirror's view at once with `outdated: true` and
  `pulledAt`. The pull continues in the background; when it completes with different children the
  owner sends a `changed` notice, and the next listing is fresh.
- A folder never pulled, or whose view is older than `view_max_age`, has nothing to fall back on:
  the listing waits for the pull and fails with the pull's code (`unreachable` when the store is
  silent). A failed listing is never an empty folder. An expired view is not deleted: the next
  completed pull replaces it.
- **A pin holds the views that lead to it.** `restore` of a file records its pin's deadline as a
  **view hold** on the file's folder and on every ancestor up to the root
  ([04 §2.3](../04-checkout-cache.md#23-mirror-entries-and-markers)), needing no store to do so. A
  view is answered until its hold passes, whatever its age: a file made available offline stays
  reachable by name for as long as its pin holds its bytes, however the pin was set or extended.
- The view's age is carried in `pulledAt` for the host to show.

**Opens: serve the version known here.**
- The pull of rule 3 waits at most `pull_patience`, and not at all while the breaker is
  open. Without an answer nothing is merged and the open serves the local value.
- Bytes come from the chunk cache. A read that needs a chunk the cache lacks waits for the store as
  any read does and fails with DEADLINE ([failure-model.md](../algorithms/failure-model.md)) when it
  stays silent. A pinned file ([08 §3.4](../08-frontends.md#34-evict-and-restore)) is read whole
  without the store.

**Mutations: accepted, pushed later.**
- A destination never pulled, and not created by this client, has no view to check a name
  against: the mutation waits for its pull and fails with the pull's code, as a listing does
  ([publication.md](../algorithms/publication.md) §4.11). A folder this client created and has not
  published needs no pull: the main holds nothing in it.
- Otherwise the destination pull of rule 2 waits at most `pull_patience`. Without it the mutation
  proceeds on the local view, records its before-values and is answered
  ([publication §4.1](../algorithms/publication.md#41-a-local-operation)); it stays pending, across
  restarts, until a push commits it once the store returns.
- An exclusive creation checked against an out-of-date view may meet a name a peer took meanwhile.
  The arrival before the push settles it: the peer's item keeps the name, this client's is kept as
  a conflicted copy, and nothing is overwritten.
- `write` with `await` answers once the content is committed or its upload or push has started
  failing; `isUploaded` in the reply's item says which.

**What does need the store.** `share`, `restore` of bytes not yet cached, the first listing of a
folder, and a mutation in a folder never pulled answer `unreachable`. `status` never touches the store.

**Recovery.** When a store request succeeds after the owner answered `unreachable`, or answered a
listing `outdated` because the breaker was open, the owner sends the `recovered` notice. A host that
showed an offline state clears it and re-lists what it displays.

### 3.4 What is left out

- The background cycle, `sync` and `full_resync`. The change feed is kept, over the held folders
  only (§6), for a host whose platform learns of changes from it (the iOS working set,
  [ios.md §5.1](ios.md#51-the-working-set)); the Android host does not read it and re-lists what it
  displays on notices (§4.2).
- Subscriptions: there is no socket. The notice sink carries the same events (§4.2).
- Symlinks: the platform's document model has none, so the host creates none. Its config leaves
  `symlinks` out and takes the policy its main states ([05](../05-ops-config.md) §2.1): a value of
  its own would be refused wherever the main states another.
- Ranged writes and `close`: the only write is whole-body adoption of a staged file.

## 4. Host environment

### 4.1 What the host provides

Before the core initialises:

1. **Home**: a private directory of the host. The config and cache locations derive from it, as on
   Linux with no XDG overrides.
2. **Trust store**, optional: the path of a PEM bundle of certificate authorities. The core's TLS
   client uses it for every connection ([security-model.md §9](../algorithms/security-model.md#9-tls)).
   Boot fails, naming the trust store, when the file is missing or holds no certificate; an empty
   path is a path, and fails so. A host gives none by passing no path at all, and has connections verified against the system's store, which only a platform TLS
   implementation reads ([security-model.md §9.2](../algorithms/security-model.md#92-implementation-per-host)); iOS gives none.
3. **A log sink** `(level ∈ {debug, info, warn, error}, message)`.
4. **A notice sink** (§4.2).
5. **Transfer roots** ([security-model.md §7.3](../algorithms/security-model.md#73-paths-passed-over-ipc-confused-deputy)):
   one directory under home that every `staging` and `dest` path MUST lie in, shared by every domain.
6. **A keystore** of three calls, the vault's on this host
   ([vault §6.1](../extensions/vault.md#61-the-keystore)): `put(domain, keyId, K)`,
   `get(domain) → (keyId, K) or none` and `delete(domain)`. The host seals K with AES-GCM under a
   non-exportable Android Keystore key that needs no user authentication (the owner reads it
   unattended at boot), and keeps the sealed bytes in its no-backup storage
   ([security-model.md §10.6](../algorithms/security-model.md#106-vault-keys-and-passphrases)). A
   call that fails answers its reason; the core then keeps K in memory. The calls are made on a
   thread of the core's and MUST NOT call back into the bridge.
7. **Resource bounds**, optional, for a process the platform caps in memory: how many executors
   run work in parallel, how much may-block work ([01 §6.5](../01-core.md#65-scheduling)) is in
   flight at once, and how far the heap may grow before the core gives freed memory back to the
   system. They hold for the life of the process; absent, the core's defaults apply. The core
   checks the last one after every request.

**Cleartext.** The core's network traffic does not go through the platform's network stack, so the
platform's cleartext switch does not reach it. On this host the core MUST refuse to connect to a
cleartext URL whose host is neither a loopback address nor a local-network host
([security §9](../algorithms/security-model.md#9-tls)), even when a config names one, and
`check_config` MUST refuse such a config.

### 4.2 Notices

The one call from the core to the host other than the log sink and the keystore. A notice is one JSON object, the
event a subscriber would receive ([08 §3.8](../08-frontends.md#38-events)):

- `{"event":"changed","domain":D,"id":N,"refs":["root","d:<id>",…]}`: the children of these folders
  changed (§3.2), or an item in them changed state (a write was committed, a pin was set or dropped).
- `{"event":"recovered","domain":D,"id":N}` (§3.3).

Notices are hints: a lost one costs promptness, never correctness. The sink is called on a thread of
the core's; it MUST return quickly and MUST NOT call back into the bridge from inside the call.

### 4.3 Threads

The host calls the core from threads it owns (binder threads, descriptor callback threads, worker
threads). The core MUST accept calls from threads it did not create, MUST block only the calling
thread, and MUST apply the per-domain serialisation of
[08 §3.5](../08-frontends.md#35-rules-the-handler-enforces) whatever thread a call arrives on. Every
piece of state a call touches, the handle table included, is touched only on the scheduler. A call
leaves nothing of the core on its thread once it returns: a host MAY make each call from a new
thread that then ends, as the iOS File Provider does for every callback.

## 5. The bridge

All text crosses as **UTF-8 byte arrays**, never platform strings: names may hold characters outside
the Basic Multilingual Plane, which the JVM's native string encoding cannot carry.

| Operation | In | Out | Semantics |
|---|---|---|---|
| `check_config(domain, candidate?)` | domain; optionally a config's text | `""` or error text | Loads and validates the config, or the candidate text in its place, and selects the domain, starting nothing, writing nothing and taking no lock. Callable before or after any boot. |
| `boot(domain)` | domain | `""` or error text | §3.1. |
| `setup_link(link)` | a setup link | JSON | Fetches and opens it ([setup-link §6.1](../algorithms/setup-link.md#61-opening-a-link)), before or after boot, writing nothing: `{"from","domains":[{"name","url","secret"}],"skipped":[{"name","reason"}],"about"}`, each joinable domain with its first backend's server, or `{"error"}` with the sentence to show. |
| `vault_derive(json)` | `vault_slots`' reply with `passphrase` and `secretKey` | JSON | [vault §6.4](../extensions/vault.md#64-deriving-in-the-caller)'s derivation, before or after boot, writing nothing and taking no lock: `{"keks"}` or `{"error"}`. |
| `request(domain, json)` | domain, request | reply | One request, one reply, through the domain's handler ([08 §3.3](../08-frontends.md#33-actions)). |
| `status(domain)` | domain | text | The same report as desktop `tsync status` for this domain, with `frontend: android`. |
| `open(domain, ref)` | domain, reference | handle > 0, or −errno | Resolves the file's current version (§3.2 rule 3, §3.3) and pins it to a new handle. |
| `size(handle)` | handle | size, or −errno | The size of the handle's version. |
| `read(handle, offset, length, dest)` | | bytes served, or −errno | Bytes `[offset, offset+n)` of the handle's version. Short only at end of content; 0 past it. Each handle is its own read stream for read-ahead. |
| `close(handle)` | handle | 0 | Forgets the handle. Idempotent. |

- **A domain not booted** is refused by `request` (UNPREPARED, saying the domain is not booted),
  `status` (that sentence) and `open` (EIO), as every entry is total; the caller boots it first.
- **Handles are the process's**, unique across domains: `size`, `read` and `close` take no domain.
- **A handle serves one version.** Size and bytes both come from the version resolved at open, never
  from a later one. If that version's bytes become unavailable (a staged body replaced meanwhile),
  reads fail with EIO rather than mixing versions.
- **Errno**: ENOENT for a reference naming nothing; EBADF for an unknown or closed handle; EACCES;
  ENOSPC; EIO for anything else, a read deadline included.
- **Every entry is total.** Any failure becomes a reply, an error text or a −errno; nothing
  propagates into the host, which has no supervisor. A call before boot is such a failure. A request
  that is not JSON is answered `{"ok":false,"code":"invalid","error":"invalid JSON"}`; every failed
  request carries a code ([failure-model.md §7.2](../algorithms/failure-model.md#72-client-error-codes)).
- `busy` cannot be answered for want of an owner: the caller is the owner.

## 6. The handler on a pulled tree

The actions are [08 §3.3](../08-frontends.md#33-actions)'s. What differs here:

- `list_dir` takes `pull?` and answers `pulledAt?`, `outdated?` and `offline?` (§3.2).
- `full_resync`, `sync` and `subscribe` are refused `invalid`, naming the pulled tree.
- `changes_since` and `cursor` are [08 §3.6](../08-frontends.md#36-change-feed-changes_since)'s.
  Every pull's merge appends its changes to the applied log, the first pull of a folder (by state)
  included, so the feed names what peers changed in held folders as well as this client's own
  changes. A folder that leaves the view by the move rule of
  [publication §4.11](../algorithms/publication.md#411-the-lazy-tree) is reported as removed.
- `list_all` walks the mirror only and never pulls. The mirror holds what pulls brought and this
  client's own changes, so a folder never pulled is served as a row with nothing under it but what
  this client put there. The walk is written to the kept walk file as it goes
  and never held whole, depth first with each folder's children in bytewise order of names, which
  needs no sort: its order is that one, not 08 §3.7's order of paths. What it holds at once is
  bounded by the widest folder's names.
- `refresh` starts a refresh pass (§3.2).
- `evict` and `restore` on a folder walk its subtree and answer counts, as
  [08 §3.4](../08-frontends.md#34-evict-and-restore) specifies, with the pulls of §3.2 rule 4.
- Hooks: `changed` and `on_upload_done` become `changed` notices; `reannounce` and `on_stop` do
  nothing.

## 7. The `tsync android` command group (desktop)

For shells and tests on a desktop build that includes the frontend. Arguments are positional; bad
usage exits 2. Each invocation follows the one-shot rule of §2, answers through the same handler and
bridge semantics, drains, and exits.

| Verb | Request or behaviour |
|---|---|
| `stat REF` | `stat` |
| `list REF [AFTER [LIMIT]]` | `list_dir` |
| `read REF DEST OFFSET LENGTH` | `fetch_range`: the range is written into DEST at the same offset, sparse elsewhere |
| `open REF` | the session below |
| `residency REF` | `{"ok":true,"cached":n,"total":m}`: chunks of REF on this machine |
| `fetch REF DEST` | `ensure_cached` |
| `write-whole PARENT NAME STAGING` | `write` with `await` |
| `create PARENT NAME`, `mkdir PARENT NAME` | `create`, `mkdir` |
| `delete REF`, `rmdir REF` | `delete`, `rmdir` |
| `rename SRC PARENT NAME` | `rename` |
| `share REF` | `share` |
| `request JSON` | the request, verbatim: the wire a host speaks |
| `status` | the status text |

Only a verb that sends a mutating action starts the upload queue and the cycle; the others only
ensure the mirror's root.

`open REF` session: first line `{"ok":true,"size":N}` or a refusal; then for each input line
`"OFFSET LENGTH"` (offset ≥ 0, length > 0) a line `{"ok":true,"length":n}` followed by exactly `n`
raw bytes; a malformed line is answered with an `invalid` refusal and the session continues; end of
input ends it. Framing is by count, never by delimiter.

## 8. Parameters

| Parameter | Recommended | Constraint |
|---|---|---|
| `pull_freshness` | 5 s | the window in which a folder is listed again without asking the store |
| `view_max_age` | 10 days | how old a view no pin holds may be and still be answered while the store is silent |
| `refresh_patience` | 20 s | < `REQUEST_DEADLINE`; how long a `refresh` waits for its pass |
| `pull_patience` | 2 s | < `REQUEST_DEADLINE`; how long an answer the mirror can give waits for the store |
| `pull_page` | 256 entries | ≥ 1; how many log entries a pull or a refresh pass reads and merges at a time |

## 9. Conformance

An implementation MUST exhibit these properties; [09-tests.md](../09-tests.md) says how they are
checked. Properties of the shared handler are [08](../08-frontends.md)'s.

**Ownership and boot**
- A second process cannot own the domain while a host does; a desktop command meeting an `app`
  holder is refused naming it, and otherwise owns the domain for its duration.
- Deferred replica or backfill work left by a killed process is completed after the next boot.
- Two domains booted in one process each answer their own requests and notices; a domain whose
  boot fails (its lock held elsewhere, a refused backend) leaves the other serving, and a call
  naming a domain not booted is refused as §5 says.
- Every bridge entry is total, before boot included; a non-JSON request is answered with the exact
  `invalid JSON` reply.
- A thousand calls, each from a new thread that then ends, leave the process's memory where one
  thread's would.
- Concurrent reads from foreign threads return exact bytes; a read after close is −EBADF; an open of
  an absent reference is −ENOENT; a handle keeps serving the version it opened after the file is
  rewritten.
- A cleartext backend URL to a host that is neither loopback nor on the local network is refused by `check_config` and by the core.

**Freshness**
- With the mirror wiped, listing root works without any sync and reads only root; descending reads
  only that folder.
- Two listings of a folder within `pull_freshness`, and every page of one paged listing however
  far apart its pages are asked for, cost one store read; `"pull":"now"` costs one more.
- A file a peer deleted disappears from the next pull and from the mirror; a peer's new file appears;
  an open of a file a peer replaced serves the new version, also while the entry that replaced it is
  not projected yet; an open of a file a peer deleted is `not_found`.
- An open of a file with a pending local change that a peer replaced discards neither content: the
  main's is at the name and the local one in a conflicted copy.
- A file whose creation is pending survives a pull; a file whose removal is pending is not listed
  back; a folder holding a pending command whose push keeps failing is still pulled.
- With nothing pending the owner runs no cycle, and reads the main only in pulls. Before each push it
  pulls to the head every folder that holds a pending command and each of its ancestors, and no
  other.
- A pull that changed a folder's children, and every mutation, sends a `changed` notice naming the
  folder.

**Without the store**
- With the store silent, a previously listed folder is answered within `pull_patience` with
  `outdated: true` and its `pulledAt`, and `offline: true` once the breaker is open or a pull has
  ended `unreachable`; with the breaker open it is answered without waiting; a
  never-listed folder, and one last pulled more than `view_max_age` ago that no pin holds, answers
  `unreachable`, never an empty listing.
- A file pinned in a folder whose ancestors were pulled long before, and a pin extended while the
  store is silent, stay reachable from the root until the pin's deadline.
- A listing answered `outdated` on patience alone, or by `"pull":"background"`, is not `offline`, and is followed by a `changed`
  notice when its pull completes with the same children.
- With the store silent, a cached file opens and reads; a pinned file reads whole; `create`,
  `mkdir`, `write`, `rename` and `delete` in a previously listed folder succeed and are committed
  after the store returns, across a process kill.
- When the store returns, the host receives `recovered`, and a `changed` notice for each folder
  whose background pull found different children.
- An exclusive creation made offline onto a name a peer took meanwhile replaces nothing and ends as
  a conflicted copy.

**Command group**
- Every verb is driven by a spawned process per call, and the registered verbs are exactly the ones
  tested.

## 10. Rationale (do not undo)

- **Linked core, not a daemon or a process per call.** Android reaped the daemon; per-call processes
  had no read-ahead state and could not be ordered against the upload queue.
- **Pulled tree.** A host without a long-lived process cannot keep a full tree current: every boot
  would owe an arrival over the whole domain before a listing could be trusted, where a pull owes
  one folder.
- **Pulls merged with pending commands, never skipped because of them.** Skipping froze a folder for
  as long as one push kept failing.
- **An open pulls the file's folder, it does not read the file's record.** A record installed
  without its merge would overwrite a pending edit, and one key brought to the head alone would
  leave its folder's view at two positions.
- **Answer the last view, flagged, rather than fail.** A listing that failed whenever the store was
  silent made cached and pinned files unreachable exactly when they mattered.
- **A view expires, unless a pin holds it.** A listing weeks old shown as the folder's contents
  misleads more than it helps. Tying the bound to the pin lifetime did not keep pinned files
  reachable: a view ages from its own folder's pull, not from the pin, so the folders above a file
  pinned later expired first.
- **Freshness is judged per process, on the monotonic clock.** A wall-clock stamp read after a clock
  jump would call an old view fresh.
- **Read-ahead keyed by handle, not by file.** A probe elsewhere in the file must not reset a
  sequential reader.
- **A handle is a version.** A handle that was a key served a rewritten file's new bytes under its
  old size.
- **Notices, not tracking.** The core does not know what the platform displays; the host does.

---

Implementation notes for this subsystem: [../ocaml/frontends/android.md](../ocaml/frontends/android.md).
