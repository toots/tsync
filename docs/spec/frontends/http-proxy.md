# The http-proxy frontend (store server, share server, status page)

The generic seam (descriptor, domain wiring, launcher, stop protocol, error codes) is **[the frontend contract](../08-frontends.md)**. The wire (signing, canonical target, key encoding, endpoint grammar, framing, long-poll parameters, status codes) is owned by **[the http-proxy wire](../backends/http-proxy.md)**. Every security mechanism the server applies (authentication, confinement, share capabilities, limits, output escaping, status authorisation) is owned by **[the security model](../algorithms/security-model.md)**. This file specifies what the server does behind each endpoint.

OCaml notes: [ocaml/frontends/http-proxy.md](../ocaml/frontends/http-proxy.md).

---

## A1. Problem

One tsync host holds a domain's stores (a local disk, a NAS, a bucket it has credentials for). Other tsync clients want those stores as *their* backend without holding the credentials or reaching the storage directly. Recipients of public share links need to fetch a shared file or folder over HTTPS with no tsync installed.

The http-proxy frontend is an HTTP(S) server that does both:

- **Store server.** An authenticated, admission-bounded re-export of each served domain's *composite store*. Bytes in, bytes out. It does not present the checkout, the mirror or item references; a remote client runs its own core against it as an ordinary `http-proxy` backend.
- **Share server.** With `shares: true`, `/s/<token>…`, unauthenticated, token as credential: file download with ranges, viewer page for a media file, folder browse page, folder listing JSON, per-child bytes, streamed ZIP of a folder.
- **Status page.** `/` serves a static login page that signs `/stats` requests in the browser.
- **Setup links.** `/join/<token>`, unauthenticated, whatever `shares` says: the page of a setup link and its sealed payload ([setup-link §7](../algorithms/setup-link.md#7-the-page)).

It is not a presenter of files: it installs no request-handler hooks, answers no item references and keeps no view that change notices refresh.

**One server deep.** This document specifies a listener whose domain's main is a store it reaches directly. A listener whose domain's main is itself an http-proxy backend, one server behind another, is outside it: nothing here says what such a listener states to its clients or which machine projects their entries, and no test covers it. An operator may still build one, with `projectCommits` off where needed; it comes with no guarantee.

---

## A2. Mapping onto the frontend contract

| descriptor field | value |
|---|---|
| name / CLI group | `http-proxy` / `http-proxy` |
| availability | the contract's generic chunk-store availability rule |
| serving | a daemon listening on the proxy control socket |
| tree | replicated |
| commands | none |
| option spec | §A3 |

Domain wiring used ([contract](../08-frontends.md)): each served domain's composite store, stats and diagnostics, and `peers` (the other frontends serving the same domain on this host, for the whole-domain status). File operations and the shared request handler are not used.

**Process.** One store server per host serves every domain configured with an `http-proxy` binding. It is the **store server** role of [07 §2.1](../07-daemon-cli.md#21-roles): it owns no domain's local state (no mirror, chunk cache, staged tree or sync state). Share content streams from the stores (§A9.4). Deferred work its writes owe (replica and backfill jobs the composite records) is submitted to the domain owner's inbox ([durable-queue §4.2](../algorithms/durable-queue.md#42-ownership)), and the owner is poked to take it. The server runs no cycle and converges nothing; a client that creates a log entry through it creates an object on the main, which the owner's cycle fetches like any peer's entry ([publication §4.3](../algorithms/publication.md#43-fetch)).

---

## A3. Configuration

Options live per domain in the domain's `frontends` array, e.g. `{"type":"http-proxy","port":8443,"secret":"…","shares":true}`. All bindings are considered together because they share one listener.

| option | type | default | scope | rule |
|---|---|---|---|---|
| `port` | int 1–65535 | 443 with TLS, else 80 | listener | at most one distinct value across bindings |
| `bind` | comma-separated addresses | all addresses with TLS, loopback without | listener | same uniqueness; plaintext on a non-loopback address only when named here: a TLS terminator on another host, or clients on a trusted local network, whose answers the server signs ([security §9](../algorithms/security-model.md#9-tls), [§4.3](../algorithms/security-model.md#43-answers)) |
| `max_concurrent` | int > 0 | derived (§A5) | listener | same uniqueness |
| `ssl_certificate`, `ssl_certificate_key` | paths | blank = plaintext | listener | same uniqueness; both or neither |
| limit options of [security §11](../algorithms/security-model.md#11-request-size-and-time-limits-listener) | sizes, durations, counts | as listed there | listener | same uniqueness; positive |
| `sites_root`, `sites_url` | path, URL | blank = none | listener | same uniqueness; both or neither. A directory this server publishes site shares into, and the base URL the operator's own static file server serves it at, with listings off and a folder answered by its index page (§A9.9). `sites_url` is `https://`, or `http://` on a loopback host, with no query or fragment; one trailing `/` is trimmed |
| `push_key`, `push_key_id`, `push_team_id`, `push_topic` | path, strings | blank = no pushes | listener | same uniqueness; all four or none. Turn pushes on (§A4.7): the team's APNs signing key (a `.p8` file, made for Sandbox & Production: a sandbox key cannot push to a TestFlight or App Store build), its identifier, the Apple team, and `<app identifier>.pushkit.fileprovider`. Startup fails, naming the option, when the key does not read as a P-256 private key, when its file's mode is wider than the owner's, or when the build cannot push (`build-info` says `push: none`) |
| `secret` | string, secret | — | per domain | required, at least `min_secret_length` characters. A binding without one inherits the value iff every binding that sets one agrees on it. |
| `shares` | bool, or a backend name | false | per domain | never inherited. `true`: serve `/s/` for this domain. A name: the domain's links are that member's (§A4.6), and `/s/` is not served for it. The name MUST be the domain's main or one of its replicas, whose capabilities give a `share_url`: never a backfill, which is not guaranteed to be in sync, nor an archive, which is never written. Otherwise startup fails naming the option |
| `shareLogo` | absolute path | blank = the tsync logo | per domain | never inherited. The image the cards of the domain's share links show in place of the generic one (§A9.8): a **valid logo** (§A9.8), read once at startup. Startup fails naming the option when `shares` is off, when `shares` names a backend that is another tsync server (that server answers the links, with its own logo), or when the file is missing or not a valid logo |
| `readOnly` | bool | false | per domain | never inherited |
| `uploads` | bool | false | per domain | never inherited. Take whole-file uploads into the domain (§A4.8), committed through the domain's owner on this host |
| `projectCommits` | bool | true | per domain | *advanced*; never inherited. The serving host's owner of the domain projects the entries created through this listener ([publication §4.6](../algorithms/publication.md#46-projection-the-tree-follows-the-log)): the listener states that owner as the domain's projector and wakes its cycle when a create of a log entry is won. `false` leaves each entry to its author. With it on, every writer of the domain's main MUST reach it through this listener: the serving owner then projects every entry of the domain |
| `maxEntryCommands` | int ≥ 1 | 4096 with `projectCommits` on a domain whose main is a local store, else the domain's | per domain | *advanced*; never inherited. The entry size the listener states to its clients ([05 §2.1](../05-ops-config.md#21-schema-and-validation), domain-wide settings): a projection that crosses no network takes thousands of commands in the time a remote one takes a few hundred |

- An empty string equals unset.
- Only `secret` inherits: a domain that sets none is either covered by the one value every other binding agrees on or refused. `shares` and `readOnly` change what the listener exposes or accepts for a domain, so they are taken from that domain's own binding alone; enabling share links for one domain never enables them for another.
- Every listener option is validated before the listener starts; a violation fails startup with a message naming the option.
- TLS is terminated in-process from PEM files, or by a reverse proxy meeting [the wire's transport rules](../backends/http-proxy.md#2-transport).
- Secrets are masked wherever options are reported ([security §10.3](../algorithms/security-model.md#103-masking)).

---

## A4. The store server

### A4.1 Routes

At start the server builds one route per served domain:

| field | source |
|---|---|
| `roots` | the domain's four roots `tsync/<d>/`, `tsync/corrupted/<d>/`, `tsync/verify-jobs/<d>/`, `tsync/gc-jobs/<d>/` ([02-remote-model](../02-remote-model.md) key layout) |
| `cursor` | the domain's cursor key |
| `secret`, `read_only` | §A3; `read_only` = the domain's own read-only flag or the `readOnly` option |
| `domain_settings` | the domain-wide settings in force for the domain: configured, else the default; `maxEntryCommands` from the option of that name; the `projector` with `projectCommits` |
| `wake` | with `projectCommits`, a call that asks the domain's owner on this host for a cycle that projects, without asking it to push; made when a create under the domain's log prefix is won, beside the answer and never awaited by it |
| `store` | the domain's composite store |
| `shares` | none, `self` (the route serves `/s/`), or a member of the domain (§A4.6) |
| `peers`, `traffic` | peer sockets; per-domain byte counters |

### A4.2 Request pipeline

The order is the wire's ([§6.1](../backends/http-proxy.md#61-processing-order)). Server-side detail:

1. Share and status-page paths are dispatched first, without authentication.
2. Request line and headers are read under the header limits and timeout. The answer's receipt stamp ([wire §2](../backends/http-proxy.md#2-transport)) is read on the clock as the head completes.
3. The operation is parsed from method, path, query and declared body length. Every key and prefix is checked against the grammar here.
4. The route is selected (§A4.3), the timestamp checked, and, for data operations, an admission slot taken (§A5) **before** the body is read.
5. The body is read within its size limit and the listener-wide body-memory reservation, then the signature is verified and every named key confined to the route.
6. The operation executes against the route's composite store (§A4.4).

A request refused at any step releases its slot and its reservation.

### A4.3 Route selection

Given the operation's first key or prefix `k`:

1. If `k` is under one route's `roots`: that route (roots are disjoint because domain names are validated).
2. If `k` is under the share space `tsync/shares/`: among the routes whose secret verifies the request, the one whose domain the share manifest names (the request body for a PUT, the stored manifest for a GET or DELETE). A key or prefix in a domain's share cache `tsync/shares/cache/<d>/` goes to `d`'s route; a listing of the share space to the first route whose secret verifies, and it holds that route's cache alone; any other key of the share space to none. The route's share-space operations, and the stored manifests it reads to decide, are its **share store**'s: its member with `shares` naming one (§A4.6), else `B`. Share-space rules: [security §6.4](../algorithms/security-model.md#64-the-share-space-on-a-listener).
3. Else no route: answered as a failed signature.

### A4.4 Behaviour per endpoint

`B` is the route's composite store. Bytes sent and received are counted into the process totals and the route's traffic (down = sent to the client).

| op | admission | behaviour |
|---|---|---|
| get | data | `B.get_opt`; 200 with the bytes; absent → 404 |
| ranged get | data | `B.get_range`; 200 / 404 |
| watch | none | §A7 |
| head | none | `B.head_opt`; 200 with size, time, etag and checksum headers; 404 |
| put | data | writable check (§A4.5); `B.put` → 200 |
| claim | none | writable check; `held = B.put_if_absent` → 200 with `held` |
| conditional put | data | writable check; `B.put_if_unchanged` → 200 `Written` / 412 `Changed` |
| checksum | data | `B.compute_checksum`; 200 with `<algo>:<value>`; 404. It reads the whole body on this host, hence a data operation |
| delete | none | writable check; `B.delete` → 200 removed / 204 nothing there |
| get-multi | data | every key read; frames in request order |
| children-multi | data | §A8 |
| delete-multi | none | writable check (no share exemption); `B.delete_multi` → 200 |
| copy | none | writable check on `dst`; `B.copy` server-side → 200 |
| list | none | `B.list_prefix`; listing JSON with etags and checksums. On the share space, the listing holds the route's own share cache alone ([security §6.4](../algorithms/security-model.md#64-the-share-space-on-a-listener)) |
| max-concurrency | none | the listener's bound (§A5), else 404 |
| share-url | none | `shares` is `self` → `{"self":true}`; a member `M` → `M.capabilities(prefix).share_url` → `{"url":u}`; else `B.capabilities(prefix).share_url` → `{"url":u}`; else 404 |
| verified | none | `{"verified": c.verified, "gated": c.gated}` of `c = B.capabilities(prefix)` |
| push-register | none | §A4.7; 404 without the `push_*` options |

**Garbage collection.** Every write into the log, the manifest area or the version area (put, conditional put, claim, copy into those areas) passes the store driver's reference gate ([gc.md §5.4](../algorithms/gc.md#54-the-collection-interlock)): during a run it promotes the named chunks, and it refuses a write naming a chunk the main lacks with 409 `missing_chunks` listing them ([wire §6.2](../backends/http-proxy.md#62-failure-kind-header)). A remote client creates a log entry with a claim, so its commit is gated here like a local one. During a run, chunk reads (get, range, head, checksum, get-multi) are answered from either space ([gc.md §5.8](../algorithms/gc.md#58-chunk-access-is-scoped-by-the-driver)).

### A4.5 Read-only

`writable(k)` holds iff the route is not read-only, or `k` is a share manifest key (publishing or revoking a link changes no domain content). A write that fails it is 403 `read-only domain`. Reads are unaffected.

### A4.6 Shares on a member

A domain whose links are served by a share endpoint beside one of its copies (a bucket's share function) names that member in `shares`. Its clients then get that endpoint's links, and the listener carries no share traffic.

- A creator on this host makes its links on the same member ([05 §4.11](../05-ops-config.md#411-share)), so the host and its clients hand out one endpoint's links.
- Every share-space operation of the route goes to the member's store directly, not through `B`, as a creator on this host writes it ([05 §4.11](../05-ops-config.md#411-share)). Its writes pass the write guard first ([replication §4.9](../algorithms/replication.md#49-write-guard)).
- A manifest write goes through `put_share` ([replication §4.3](../algorithms/replication.md#43-running-jobs-every-job-converges-a-key-on-the-source)), which marks the share pending while the member may not hold its target. A client cannot ask the member itself: its reads of the domain reach the main. The answer to a claim is the manifest as the client sent it, also when the one held differs only by `pending`, so a claim sent again after a lost answer still reads as won; a read answers the manifest as stored.
- The member's share function cannot read this host's config, so the domain's `shareLogo` is copied to the member as `tsync/<domain>/share-logo` ([02 §2.3](../02-remote-model.md#23-backend-key-layout)). Once listening, the server compares the member's object with its logo, writes it when they differ, and deletes it when the option is unset, logging each change it makes. It works behind the write guard and in the background, trying again every `SHARE_LOGO_RETRY` until it succeeds, so an unreachable member delays neither startup nor any request. Hosts naming the same member MUST set the same logo. A member that is itself a tsync server is never written.

### A4.7 Pushes

With the `push_*` options set, the listener tells the iOS clients of a domain when another client changed it
([ios.md §5.3](ios.md#53-pushes)).

- **Registrations** are the listener's own state, kept in its data directory, one file per domain,
  replaced atomically: per client uuid, the token, environment, File Provider identifier and when it
  last registered. A registration of a client replaces its previous one. A registration is dropped
  when APNs answers 410, or 400 `BadDeviceToken`, for the token it still holds (one renewed while the
  push was on its way is kept), and when not renewed for
  `push_registration_max_age`.
- **Trigger.** When a create under the domain's log prefix is won, beside the answer and never
  awaited by it, every registration of the domain except the entry's `author`'s is due a push.
  An upload that commits a write ([§A4.8](#a48-whole-file-uploads)) makes every registration of the domain due
  one, the uploading phone's included: no File Provider of its wrote the file.
- **Coalescing.** A registration gets at most one push per `push_coalesce`. A push due inside that
  interval is sent at its end, once, however many entries were won meanwhile.
- **Sending.** An HTTP/2 POST to `https://api.push.apple.com/3/device/<token>`, or
  `api.sandbox.push.apple.com` for `development`, with headers `apns-push-type: fileprovider`,
  `apns-topic: <topic>` and `authorization: bearer <JWT>`. The JWT is ES256 by
  the key, header `{"alg":"ES256","kid":<keyId>}`, claims `{"iss":<teamId>,"iat":<seconds>}`, made
  again every `push_auth_renewal`. The body is
  `{"container-identifier":"NSFileProviderWorkingSetContainerItemIdentifier","domain":<File Provider identifier>}`.
  Pushes go through libcurl, an optional component ([10 §4.3](../10-delivery.md#43-optional-components)),
  which keeps its connections to APNs open between pushes.
- A failed push is logged with APNs's reason and not retried: the next change pushes again, and the
  phone's background runs catch up ([ios.md §5.2](ios.md#52-in-the-background)).
- Pushes go to APNs one at a time; one waiting for its turn holds no thread.
- The domain's secret is a registration's only authority: a holder of it can register under any client uuid, as it can already write the domain.
- The listener counts pushes sent and failed, and registrations dropped, in its counters (§A12).

| Parameter | Recommended | Constraint |
|---|---|---|
| `push_coalesce` | 10 s | the shortest interval between two pushes to one registration |
| `push_registration_max_age` | 60 days | a registration not renewed for this long is dropped |
| `push_auth_renewal` | 30 min | between 20 and 60 min, APNs's bounds for a token's age |

### A4.8 Whole-file uploads

With `uploads`, the listener takes a domain's files whole ([wire §5.7](../backends/http-proxy.md#57-whole-file-uploads))
and commits each through the domain's owner on this host, as a frontend writes a file: the listener
still writes no local domain state, and the owner chunks, stages and uploads the file as any other.

- **Spool.** An upload's bytes go to `<data dir>/uploads/<id>`, beside its record `<id>.json` (domain,
  path, created, base, declared length, and once committed the commit's answer), the record replaced
  atomically, the directory 0700. The bytes received are the spool file's size. They survive a restart, so an
  upload resumes across one. Bytes are written to disk as they arrive: an upload holds no body memory
  and no admission slot (§A5), since it does not touch a store.
- **Limits**, checked before a creation reads its body: at most `max_uploads` uploads receiving at
  once, the declared length at most `max_upload_size` (the `Upload-Limit` and `/upload-limit`
  answer), and the spool's file system left with at least `upload_free_floor` after every
  incomplete upload's remaining bytes. Past one, 503 or 413 ([wire §5.7](../backends/http-proxy.md#57-whole-file-uploads)).
  A connection that stops sending is closed after `idle_timeout` and its upload kept for a resume.
- **Expiry.** An upload neither complete nor touched for `upload_resume_ttl` is deleted with its
  record; so is a committed upload's record after the same time. Swept at start and every hour.
- **Commit**, once every declared byte is received, its `contentId` computed over the spool:
  1. The parent folders of `path`, from the root, each `stat` by `parentRef` and `name` and made with
     a non-exclusive `mkdir` when absent ([08 §3.3](../08-frontends.md#33-actions)).
  2. `stat` of the file: when its `contentId` equals the upload's, the commit is done with that row,
     nothing written. A retry, or a replay, of an upload already committed lands here.
  3. Else `write` by `parentRef` and `name` with `staging` = the spool file and `createdNs` =
     `created`; with `base` when the upload has one, which puts the file aside when the version there
     is another ([conflict resolution §7](../algorithms/conflict-resolution.md#7-a-local-write-against-a-stale-base)),
     else with `exclusive`, whose `exists` is the 409 of the wire.
  4. The answer is the commit's once the owner adopted the file; it does not wait for the upload to
     the stores. The record keeps the answer, so a `HEAD` after a lost answer repeats it.

  The owner is reached on its socket ([07 §4.1](../07-daemon-cli.md#41-sockets)). Not answering, or a
  transient failure, is 503 with the spool kept complete: the next append of 0 bytes, or a new
  creation, commits it. The spool lies under the owner's staging root
  ([security §7.3](../algorithms/security-model.md#73-paths-passed-over-ipc-confused-deputy)), the
  user's home where the host declares no other.
- A read-only domain refuses the creation 403.
- The listener counts uploads started, resumed, committed and refused, and bytes received (§A12).

| Parameter | Recommended | Constraint |
|---|---|---|
| `max_uploads` | 8 | uploads receiving at once |
| `max_upload_size` | 64 GiB | the largest file taken |
| `upload_free_floor` | 2 GiB | free space kept on the spool's file system |
| `upload_resume_ttl` | 24 h | an idle incomplete upload's lifetime |

---

## A5. Admission

- One listener-wide bound of `max_concurrent` data operations (get, ranged get, get-multi, children-multi, put, conditional put, checksum) in flight, body read included. Past it, requests wait in a bounded queue; a request that finds the queue full is answered 503 `busy` at once.
- Other operations are not held behind data operations: metadata must never wait behind transfers, and a watch holds for up to 30 s by design. They are bounded by `max_connections`.
- **Bound**, derived once at start and logged with its origin: `max_concurrent` from config; else the minimum of the routes' stores' `max_concurrency` capabilities, ignoring stores with no opinion or whose query fails; else `default_max_concurrent` (16). It is published at `/max-concurrency` so clients hold their own excess.
- Share responses have their own bound (`max_share_responses`, [security §11](../algorithms/security-model.md#11-request-size-and-time-limits-listener)).

Rationale: a client opening one large file can ask for many ranges at once; unbounded reads on a USB-backed store exhausted the block layer with no throughput gain. Refusal past the queue is backpressure a client backs off from.

---

## A6. Error mapping

| situation | status | body | `x-tsync-kind` | log |
|---|---|---|---|---|
| store failure of a permanent kind | 409 | the failure's reason (for `missing_chunks`, the key list of the wire) | the kind | info |
| store failure of kind load (the backend throttles) | 503 | reason | — | info |
| store failure of another transient kind, or unexplained | 500 | reason | — | error |
| gate full, body memory exhausted | 503 | `busy` | — | — |
| read-only violation | 403 | `read-only domain` | — | — |
| bad signature, stale timestamp, unserved domain, key outside route | 401, with `Date` | `unauthorized` | — | — |
| absent object on get, range, head | 404 | empty | — | — |
| malformed call | 400 | `bad request` | — | — |
| body too large | 413 | `too large` | — | — |
| path not in the API | 404 | `not found` | — | — |

The reason text is the classifier's reason, never a generic message. Kinds are mapped per [failure-model §7.4](../algorithms/failure-model.md#74-peer-server).

---

## A7. Watch coalescing

Purpose: many clients waiting on the same cursor cost the store one watch, not one each.

**Token.** A key's watch token is its current body, trimmed of surrounding whitespace; absent object = no token. `differs(current, last_seen)`: `last_seen` absent → true iff current present; present → true iff current absent or not equal.

**Gate table.** A map from **(route, key)** to `{token?, waiters, watching, woken}`, where `woken` is a broadcast signal. Watches are only accepted on a route's cursor key, so the table holds at most one gate per served domain.

**Request** (`wait` already validated and clamped):

1. Get or create the gate.
2. Read the key's current token from the store now and store it in the gate: the gate's token may predate the client's, and holding a request through a change that already happened is the one thing a watch must not do.
3. `deadline = now + wait`, on the monotonic clock.
4. Increment `waiters`; if the gate is not `watching`, mark it and start its loop. Increment-and-start and the loop's check-and-remove MUST be mutually exclusive.
5. Repeat: if `differs(gate.token, last_seen)` → 200; else if the deadline passed → 204; else wait for `woken` or the remaining time. Both answers carry `x-tsync-watched: 1` and an empty body.
6. Always, on exit: decrement `waiters`.

**Gate loop**, one per gate, runs only while someone waits:

- If `waiters = 0`: remove the gate, clear `watching`, exit, atomically with respect to step 4.
- Else: `B.watch(key, last_seen = gate.token)` (returns when the key may have changed or after its own bounded interval), re-read the token, store it, broadcast `woken`, repeat.
- On failure: log, sleep `watch_retry` (30 s), repeat.

A gate's token is written by arriving requests and by the loop; each write is a fresh store read, so last writer wins safely, but the write MUST be atomic.

---

## A8. Bulk answers

- **children-multi**, for each prefix in request order:
  1. `B.list_prefix(prefix)`; the child objects (not the namespace key, not internal leaves) are the entries whose bodies are sent; the whole listing is sent as the folder's listing.
  2. `size` = sum of the child objects' listed sizes.
  3. `size > bulk_answer_budget` → skip this folder. Else if a folder is already taken and the running total plus `size` exceeds the budget → stop. Else take it: read the bodies and append.
  The decision is made from listed sizes before any body is read.
- **get-multi**: sizes are unknown before reading; the answer is bounded by `bulk_keys_max` and the client's packing.

---

## A9. Share server

Capability rules (token, expiry, revocation, domain confinement, manifest validation) are [security §6](../algorithms/security-model.md#6-share-capabilities). The manifest format is [02-remote-model](../02-remote-model.md).

### A9.1 Dispatch

`GET` or `HEAD` `/s/<token>[/<sub>]` (other methods → 405). `token` is the first segment after `/s/`, `sub` the rest. With one share-serving route, it handles the request. With several, each is asked in config order whether the token's manifest loads from its store **and** names its domain; the first that claims it handles the request; if none does, the first share-serving route handles it, so its refusal (bad token, not found, expired) is the answer.

### A9.2 Loading the token

1. The token MUST satisfy the token grammar ([security §6.1](../algorithms/security-model.md#61-token)), else 400 `bad token`.
2. Read `tsync/shares/<token>` from the route's store, never the mirror. Absent → 404.
3. Parse and validate per [security §6.3](../algorithms/security-model.md#63-a-share-never-leaves-its-domain): unparseable or invalid → 502 `corrupt share manifest`; another domain → 404.
4. Expiry: missing, non-numeric or past → 410 `link expired` ([security §6.2](../algorithms/security-model.md#62-lifetime)).
5. `type` = `file` (target: the manifest key) or `dir` (target: the folder id); `setup` → 404, as an absent token ([setup-link §4](../algorithms/setup-link.md#4-sealed-manifest)); else 502 `unknown share type`.

Refusals are `text/plain` bodies `<message>\n`. Any other failure is 500 `internal error`, logged.

### A9.3 Routes

| target | sub | answer |
|---|---|---|
| file | `""` | a media file asked for by a browser → the share page in file mode (§A9.6); otherwise as `download` |
| file | `download` | the file's bytes as an attachment |
| file | `f[?json=1]` | `json` → the object below with `url` = `/s/<token>/f`; otherwise the bytes, `inline` |
| dir | `""` | the share page in folder mode (§A9.6); a site share on a server with a sites root: §A9.9 |
| dir | `download` | streamed ZIP of the folder (§A9.7) |
| dir | `prepare`, `progress` | `{"state":"ready"}`: a listener streams the archive, so it is always ready. A share function builds it first, and answers these as [object-store-common §6.1](../backends/object-store-common.md#61-folder-archives) says |
| dir | `list?path=` | resolve `path` inside the shared folder; a folder → `{"dirs":[names],"files":[{"name","size"}]}`, each sorted by lowercase name; anything else → 404 |
| dir | `f?path=[&dl=1][&json=1]` | resolve `path` (non-empty, else 400) to a file, else 404. `json` → `{"url":"/s/<token>/f?path=<pct-encoded>","name","contentType"(mime or null),"size"}`; otherwise the bytes, `inline` unless `dl` |
| dir | `p/<path>` | `<path>` percent-decoded segment by segment (a segment that is not valid UTF-8 once decoded → 400), then as `f?path=<path>`: the bytes, `inline`. A playlist's relative URIs resolve against this URL to their own files (§A9.6) |
| any | `preview` | the share's preview image (§A9.8) |
| any | `state` | `{"pending":<bool>}`, `cache-control: no-store` (§A9.10) |
| any other | | 404 |

A **media file** is one whose name maps, in the shared mime table, to `image/*`, `audio/*`, `video/*` or `application/pdf`: what a browser plays or displays by itself. Text and HTML are not media.

A **link file** is one whose name maps to `application/x-mswinurl` (`.url`), `application/x-webloc` (`.webloc`) or `application/x-desktop` (`.desktop`): a shortcut naming a web address. A file share of one is answered like a media file's, so a browser gets the page, which follows the link.

An **HLS playlist** is a file whose name maps to `application/vnd.apple.mpegurl` (`.m3u8`). It is not a media file: alone it is a list of names, and a file share of one downloads it.

A request is **asked for by a browser** when its `Accept` header lists `text/html` explicitly, as a navigation does, or when its `User-Agent` contains, ignoring case, the name of a link-preview fetcher: `facebookexternalhit`, `Facebot`, `Twitterbot`, `WhatsApp`, `Slackbot`, `TelegramBot`, `Discordbot`, `LinkedInBot`, `SkypeUriPreview`. These fetch a link to build the card a chat application shows, and only the page carries what the card is made of. `*/*`, another type or no header is not. Anything else that follows the link (a command-line client, an image element) is answered the file itself. Both answers of a media file's `""` carry `vary: accept, user-agent`.

Every file-share route reads the manifest first: a symlink manifest → 400 `cannot serve a symlink directly`; no manifest → 404. The page is never served for a file that cannot be.

**Path resolution.** `path` is split on `/`, empty parts dropped; a part equal to `.` or `..` → 400 `bad path`. Parts are resolved by name from the shared folder's id through the domain's folder namespaces on the store, taking the tree's records as they are and applying the anchor rule ([data-model/backend §5.2, §6.2](../data-model/backend.md#62-what-readers-see-mid-projection), [security §6.3](../algorithms/security-model.md#63-a-share-never-leaves-its-domain)), never through the local mirror (share keys live in inode space; mirroring them would plant phantom entries). Unusable entries in a namespace are skipped.

### A9.4 Reading bytes

- Content streams from the domain's composite store: a range fetches only the chunks it covers, read from the store (from either space during a collection), each checked against its chunk key. Nothing is assembled whole, and nothing is written to any local domain state.
- At most `max_share_responses` responses are open at once; beyond it a new share request is answered 503 before any header. Once headers are sent, a response is never refused mid-stream.
- A file's bytes are sent with a `content-length`, never chunked, since FFmpeg's HTTP reader fails on a chunked range answer once it has sought a few times. A chunk that is missing or fails its key aborts the response: the connection closes before `content-length` bytes, so the client sees an incomplete transfer, never a complete file that is shorter than its manifest (or than its `Content-Range`).

### A9.5 Headers and ranges

- `content-type` from the shared mime table by lowercase extension, else `application/octet-stream`. An extension the table's `@signatures` names is decided by the file's first bytes: when every listed offset that lies inside a non-empty file holds its byte, the signature's type, else the extension's. `.ts` is both TypeScript and an MPEG transport stream, whose 188-byte packets each start with `0x47`. A media file, an HLS playlist and the page's preview kind go by the name alone, since a listing does not read file bytes. Browser-facing headers per [security §13](../algorithms/security-model.md#13-html-and-browser-facing-output), `content-disposition` included.
- `accept-ranges: bytes` on 200 and 206.
- `Range` (single range only): must start with `bytes=` and split on `-` into exactly two parts. `a-b` with `a ≤ b` → `(a, min(b, size−1))`; `a-` → `(a, size−1)`; `-n` with `n > 0` → `(max(0, size−n), size−1)`. Numbers are decimal digits only. Parsed and `a < size` → 206 with `content-range: bytes a-b/size`; parsed and `a ≥ size` → 416 with `content-range: bytes */size`; absent or unparseable → 200 whole.

### A9.6 Share page

One template (shared with the cloud share function) serves a folder share and a media file share. It is filled in **one pass**, with the escaping of [security §13](../algorithms/security-model.md#13-html-and-browser-facing-output):

| placeholder | value | escaping |
|---|---|---|
| `__PREVIEW_KINDS__` | JSON: extension → `image`/`audio`/`video`/`hls`/`pdf`/`html`/`link`/`text` | JSON-in-HTML |
| `__PLAYER_JS__` | the embedded player script | none (constant) |
| `__OG_TITLE__` | the title: for a folder, manifest `filename` without extension; for a file, `filename` whole | HTML text/attribute |
| `__OG_DESC__` | `Shared folder · tsync`, or `Shared file · tsync` | HTML text/attribute |
| `__SHARE_DATA__` | JSON `{"base":"/s/<token>","title":<title>}`, with `"file":true` for a file share | JSON-in-HTML |
| `__OG_IMAGE__` | the absolute URL of `preview`: `<scheme>://<host>/s/<token>/preview` | HTML attribute |

`host` is the request's `X-Forwarded-Host`, else its `Host`. `scheme` is `X-Forwarded-Proto` when it is `http` or `https`, else `https` on a TLS listener, else `http`. Both are the requester's own claims: they shape only the page answered to that request, whose `vary` covers neither, so the page is `cache-control: private`.

`content-type: text/html; charset=utf-8`.

- **Folder mode** lists the folder through `list`, previews a file in place through `f?path=…&json=1`, and offers each file and the whole folder (`download`) for download.
- **Downloading the whole folder** asks `prepare`, without waiting for its answer, then `progress` every 2 s, and takes each answer, `prepare`'s included, as a progress ([object-store-common §6.1](../backends/object-store-common.md#61-folder-archives)): `ready` sends the browser to `download`; `building` shows how much of the archive is ready (`done` of `total`, or that its files are being listed); `idle` asks `prepare` again; `failed` shows the sentence and offers to try again, which asks `prepare`. Nothing is shown for an archive ready within a second. The build does not depend on the page: a visitor may leave and come back, and the next one finds the archive ready.
- In folder mode, an HLS playlist plays like a video from its `p/<path>` URL, so the segments, variant playlists and keys it names by relative URI are fetched from the same share. The page plays it with hls.js, loaded on first use from a pinned CDN URL with a subresource-integrity hash and no referrer (the page's URL is a credential); where hls.js cannot run (no Media Source Extensions) or fails to load, with the browser's own HLS player; a browser with neither (`canPlayType("application/vnd.apple.mpegurl")` empty) is shown a sentence saying so, never an empty player.
- **File mode** shows no listing: it asks `f?json=1` for the URL, displays the file in the page by its preview kind without starting playback, and offers `download`. The page carries nothing of the file but its name.
- In either mode, opening a link file reads its bytes and replaces the page with the address it names: the `URL=` line of a `.url` or `.desktop` (key matched ignoring case and surrounding spaces), the first plist `<string>` of an XML `.webloc`. In folder mode, an HTML file whose `<meta http-equiv="refresh">` names a `url=` is followed the same way; any other HTML file, or one whose bytes cannot be read, is shown in a frame with every sandbox restriction. Only an absolute `http:` or `https:` address is followed. A link file naming anything else, or nothing, is shown a sentence saying so beside the download, and one whose bytes cannot be read a sentence saying that. A link that resolves after the visitor closed its preview is dropped.
- In either mode, a browser that reports no PDF viewer (`navigator.pdfViewerEnabled` false, as on phones) is sent to the file's download (`download` in file mode, `f?path=…&dl=1` in folder mode) and shown a sentence saying so beside the download, never an empty frame.

### A9.7 ZIP of a folder

- Members are computed before the response starts, up to `max_zip_members`: a depth-first walk from the shared folder, children sorted bytewise by name, directories emitted as entries, paths rooted at `filename` without its extension. Member names are the validated leaf names ([01-core](../01-core.md)); none contains `..` or a leading `/`.
- 200, `application/zip`, attachment, no content length. The archive format is [01 §13](../01-core.md#13-streaming-zip64-archives); directory entries carry mtime 0, files their manifest's mtime.
- A member whose manifest vanished since the walk is skipped and logged; a chunk that is missing or fails its key aborts the archive as above, rather than ending its member early. A failure after headers truncates the stream and is logged.

### A9.8 Preview image

The image a chat application shows in a link's card. Every share has one, so `preview` always answers 200 once the token is loaded:

1. For a file share of an image, a video or an audio file, a stored preview image (`tsync/shares/cache/<domain>/<token>.jpg`, [02 §2.14](../02-remote-model.md#214-share-manifest-json-and-share-artifacts)) that is **valid** (below) → its bytes, `image/jpeg`.
2. Else, for such a share, on a server with a thumbnailer → make it, store it, answer it.
3. Else, or when the file cannot be served (§A9.3), or making it fails or times out → the domain's logo: on a listener its `shareLogo` (§A3), on a share function the bucket's `tsync/<domain>/share-logo` (§A4.6) when it is **valid**. Its bytes, `image/png`.
4. Else → the **generic image**: a constant PNG carrying the tsync logo and name, embedded with the template. `og:image` never points at the shared file itself, whose size nothing bounds.

**A valid preview image** is a JPEG of at most `SHARE_PREVIEW_MAX_BYTES` whose longest side is exactly `SHARE_PREVIEW_SIZE` and whose shortest side is at least `SHARE_PREVIEW_MIN_SIDE`, so a card is never blurred by upscaling nor cut to a sliver. Only tsync makes these images, so the check reads one encoder's output and nothing more:

1. The bytes start with `FF D8` and end with `FF D9`.
2. From offset 2, read segments: a marker is `FF` followed by a byte other than `00` and `FF` (further `FF` bytes before it are fill, skipped); markers `D0`–`D7` and `01` have no length; any other marker is followed by a big-endian 16-bit length counting itself, at least 2, which MUST lie within the bytes.
3. The first frame marker decides: `C0` (baseline) or `C2` (progressive), whose segment holds precision (must be 8), height, width (big-endian 16-bit, both non-zero) and a component count of 1 or 3. Any other `C1`–`CF` frame marker except `C4`, `C8` and `CC`, or reaching `DA` or `D9` first, or running out of bytes, is invalid.

A store write that is not a valid preview image is refused ([security §6.4](../algorithms/security-model.md#64-the-share-space-on-a-listener)); a stored one that is not, written behind the listener's back, is ignored as absent.

**A valid logo** has at most `SHARE_PREVIEW_MAX_BYTES`, as the preview image it stands in for, starts with the PNG signature and an IHDR chunk (length 13), and has a width and a height from `SHARE_PREVIEW_MIN_SIDE` to 2³¹ − 1. A share function ignores an object that is not one as absent.

**Making one.** A **thumbnailer** is the media helper, a separate executable that links the FFmpeg libraries and is installed apart (the `tsync-media` package), so that tsync itself never loads them; it runs once per image, given the request on its standard input so that the link's token shows in no process listing, and is killed past its deadline. A host without it never makes a preview image and nothing else changes. The image is one frame (for a video, the most representative of ten taken at even intervals, which passes over black and faded frames; for an audio file, its embedded cover, if any), cropped and turned as its container asks (a phone video filmed sideways, a rotated photo), scaled, up or down, to `SHARE_PREVIEW_SIZE` on its longest side and encoded as baseline JPEG. Its input is the shared file read over ranged requests, so only the parts the decoder seeks are fetched: a creator reads it through the link's `f`, a server through its own. A result that is not valid, or none within `SHARE_PREVIEW_TIMEOUT`, is discarded. A server makes at most one at a time, in arrival order: a request waiting for it reads the store again once its turn comes, so the requests for one share make one image. A server remembers, until it restarts, the shares it failed to make an image for and answers them the generic image without trying again. An image stored after its share was revoked is deleted again by whoever stored it. A creator makes it after the link is returned, as the separate preview operation ([05 §4.11](../05-ops-config.md#411-share)); a server, the first time `preview` is asked for a share without one. PDFs and folders always get the generic image.

### A9.9 Site shares

A share server with a **sites root** serves a site share ([02 §2.14](../02-remote-model.md#214-share-manifest-json-and-share-artifacts)) by publishing its folder there, under the rules of [security §6.5](../algorithms/security-model.md#65-published-sites), and it is then served at the **sites URL** as static files. A listener's sites root is `sites_root`, served at `sites_url` by the operator's static file server (§A3); a share function's is a sites bucket, served at its sites domain by the function itself ([object-store-common §6](../backends/object-store-common.md#6-the-share-function)). A server without one serves a site share as any other folder share.

**Static serving.** `<sites URL>/<token>/<path>` answers the published file at `<path>`. A path ending in `/`, the token's own included, answers the folder's **index page**: its child `index.html`, else `index.htm`, names matched exactly; a folder without one → 404. A folder's path without its trailing `/` → 301 to it with one, so the index page's relative links resolve inside the folder. Nothing is listed.

**`""`.** A link-preview fetcher (§A9.3) is answered the share page in folder mode, for its card. Any other request: when the site record (`tsync/shares/cache/<domain>/<token>.site`) is absent from the store, or `<token>/` from this server's sites root (the record says a server published the share whole, not that this one did), publish first; then answer 302 to `<sites URL>/<token>/`, with `cache-control: no-store` and `referrer-policy: no-referrer`. Every other folder route answers as for any folder share.

**Publishing** writes each file of the folder, resolved as by path resolution (§A9.3), depth-first and children sorted bytewise, to `<token>/<path>` under the sites root:

- Bytes as §A9.4, each chunk checked against its key; a chunk that is missing or fails its key fails the publication. A bucket makes the copy inside the provider, from chunks its verify function checked as they were written ([object-store-common §5](../backends/object-store-common.md#5-the-verify-function)), as it does a download.
- In a bucket, each object is given `cache-control: no-cache` and the type of §A9.5, except `.js` and `.mjs` → `text/javascript; charset=utf-8` and `.css` → `text/css; charset=utf-8`: the mime table types them `text/plain` for the share page's previews, under which a browser runs neither. In a directory, the operator's server gives both headers.
- Each file carries its manifest's modification time. A file already at its path with the manifest's size and that time, to the second, is kept, so a publication cut short by a time limit resumes where it stopped on the next request.
- Anything under `<token>/` that the folder does not hold is removed, so the copy is the folder and nothing else, whatever an earlier share of the same token left there.
- The site record is written last, once every file is published. A failure answers 502 `site not published`, is logged, and leaves no site record. A publication that ends with its share gone (a revocation removed the copy while it was being written) removes the copy and answers 404; one that ends with no answer about its share answers 502 and keeps the copy, without a record.
- A publication runs to its end even when the request that started it is abandoned (a gateway that gives up first). Two publications of one token write the same files, and MAY run at once; a server MAY run one at a time, a request waiting for it reading the record again once its turn comes.

**Removal.** A server with a sites root removes `<token>/` from it:

- when its share is **gone**: every share-serving route's store holds no manifest at the token, or an expired one. A store that cannot be read, or a manifest that does not parse, leaves the site in place, since one domain's outage must not unpublish another's site. Removing a site that is not there is success;
- when a request for a token is refused 404 or 410 (§A9.2) and its share is gone, before answering it;
- by a **sweep**, at least once every `SHARE_SITE_GRACE`, of each `<token>/` of the sites root whose share is gone.

A listener sweeps at startup and then on a timer; a share function as its provider file says ([11 §7](../11-infrastructure.md#7-share-function)).

### A9.10 Pending shares

A share marked `pending` ([02 §2.14](../02-remote-model.md#214-share-manifest-json-and-share-artifacts)) names content its store may lack, or hold an older version of. Every share server answers it so, after the checks of §A9.2 and before anything else:

- **`state`** answers as for any share. **`preview`** answers the stored image, else the logo or the generic image, also when nothing of a folder is there; none is made, since a failure would be remembered (§A9.8).
- **A file**, or a **site share** on a server that publishes sites: `""` asked for by a browser → the share page in waiting mode; every other route, and every path of the site on a separate sites domain → 503 `still being uploaded` with `retry-after: 30`. The file is not served although an older version may be there.
- **A folder**: the page in folder mode, with a banner saying that some files may be missing and the archive button disabled, also when nothing of the folder is there. `list`, `f` and `p` answer from what is there. `download`, `prepare` and `progress` → 503 as above, since an archive or a site is built once and would stay incomplete.
- A 404 about the folder or a name in it is answered 503 as above: absent is not known to mean gone yet.
- The page asks `state` every 15 s. Once it is no longer pending, waiting mode reloads the page, and folder mode enables the archive and lists again.
- Page and refusals carry `cache-control: no-store`.

The server cannot tell a slow upload from one that stopped: the host that owes it reports that ([replication §3.3](../algorithms/replication.md#33-durable-local-state-per-domain-and-copy)).

---

## A10. Status page, `/domains`, `/stats`

- **`GET /`**: the static status login page. The user types a secret; the page keeps it in memory only, signs `GET /stats[?totals=1|exact][&reload=1]` with Web Crypto, polls every 10 s while visible (a hidden tab does not poll; showing it again polls at once), and on 401 forgets it ("wrong secret, or clock off by more than 5 minutes"). Outside a secure context it refuses the secret ([security §10.4](../algorithms/security-model.md#104-in-a-browser)).
- **`/domains`, `/stats`, `/api/v1/stats`**: authorised and filtered per [security §12](../algorithms/security-model.md#12-status-and-discovery-authorisation). `totals=1` asks for a sampled estimate, `totals=exact` for a full count, `reload=1` (with totals) recounts.
- **Report content**, for the verified domains only:
  - per route, the domain's diagnostics section with this listener as a frontend entry `{"type":"http-proxy","shared":true,"reachable":true,"readOnly","shares"(whether it serves `/s/`),"options"(masked),"traffic"}`;
  - for every peer socket of those routes, the peer's own frontend-only `stats` answer, each ask bounded by the status collector's deadline (a silent peer is reported unreachable);
  - a process block: `frontend:"http-proxy"`, `port`, `tls`, `serves` (the verified domains), `requests` (§A12), `bytesRead`, `bytesWritten`, their rates, and the generic process fields.

---

## A11. Control socket

The store-server socket of [07 §4.1](../07-daemon-cli.md#41-sockets), access-controlled per [security §7](../algorithms/security-model.md#7-local-ipc-access-control). Served from start until stop completes, then closed and removed.

| request | reply |
|---|---|
| `{"action":"stats","arg":"…frontend…","domain":D?}` | `{"ok":true, <process block>, "domains":[{"name","frontends":[<this listener's entry>]}]}` for route `D`, or all routes when `D` is absent or unknown. Answers for itself only, asking nobody. |
| `{"action":"stats","arg":"totals,exact,reload"?}` | `{"ok":true, …}` with the full report of §A10 over **all** routes (a same-user socket) |
| `{"action":"status"}` | the same full report as `stats` with totals arguments |
| `{"action":"ping"}` | the liveness answer of [07 §4.1](../07-daemon-cli.md#41-sockets) |
| `{"action":"stop"}` | `{"ok":true}`, then stop is requested; the connection stays open |
| unknown or empty action | `invalid` `unknown action: <a>` |
| unparseable JSON, or JSON that is not an object | `invalid` |

---

## A12. Counters

- `requests`: `inFlight`, `requestsPerSec`, `dataInFlight` (gate slots held), `dataWaiting` (gate queue length), `sharesInFlight` and `sharesMax` (share responses open, and their bound), and one integer per tally: `get getRange watch head put putIfAbsent putIfUnchanged checksum delete getMulti childrenMulti deleteMulti copy list shareUrl chunkSize maxConcurrency verified share page stats domains unauthorized notFound badRequest tooLarge busy error uploadStarted uploadResumed uploadCommitted uploadRefused`, and `uploadBytes`. Keys sorted.
- Byte counters are the server's own (once per request), distinct from backend link counters.
- Counters are updated atomically.

---

## A13. Lifecycle

1. Validate listener options and build routes; a violation fails startup before any socket exists.
2. Derive the admission bound (§A5).
3. Open each served domain's composite store.
4. Start the control socket; bind the listener (a bind or TLS file failure is fatal); signal ready.
5. Serve until stop is requested (signal or control `stop`; idempotent).
6. Stop accepting connections; let in-flight requests finish within the stop grace; close what remains (clients retry an unanswered request).
7. Submit any deferred work still held in memory to the owners' inboxes ([durable-queue §4.2](../algorithms/durable-queue.md#42-ownership)), bounded by the grace.
8. Close and remove the control socket.

Background loops (watch gates, share streams) log their failures; none ends the process.

---

## A14. Concurrency

Nothing a client sends chooses how much work the server does beyond the wire's caps; each status leg is deadline-bounded. Shared state that MUST be updated atomically: tallies and byte counters; the gate table (§A7 step 4 against the loop's removal); a gate's token; admission's check-and-enqueue.

---

## A15. Conformance

- Routing: domain keys go to their domain; corrupted, verify-jobs and gc-jobs keys to their owning domain; a bulk operation whose tail names another domain's key is refused whole; share-manifest writes land in the store of the domain the manifest names, and only for a secret that verifies for that domain.
- Ranged get routes, authorises and gates like get; info operations without a prefix are 400.
- children-multi routes by first prefix, confines all, gates as data; the budget rules hold; framing round-trips.
- Read-only route: put, claim, delete, delete-multi, copy → 403; get of an absent key → 404; share-manifest put 200 and delete 204 still allowed.
- Admission: never more data operations in flight than the bound, and the bound is reached; excess waits up to the queue bound; exactly the overflow beyond it is refused 503; metadata is never held; the budget is intact after a flood. The bound is the minimum of store opinions, ignoring none, else the default.
- A body over its limit is refused without being read; a client that stops sending releases its slot after the idle timeout; a stale timestamp is refused before the body is read.
- Watch: only a cursor key is watchable; `wait` is validated and clamped; a client behind is answered 200 with the header after one store read; an up-to-date one gets 204 with the header at the deadline without further reads; N waiters on one key cost N + 1 reads for one change; gates of two routes never share a loop.
- Shares on a member: `share-url` answers the member's URL; a manifest written through the listener lands on the member and not on the main; a manifest naming a target the member lacks is refused 409 `is not on <member> yet`; `/s/` is not served for the domain; an unknown name, a backfill, an archive, or a member without a share URL fails startup.
- Share server: a whole file answers 200 with `content-disposition: attachment` carrying an RFC 5987 name and `accept-ranges: bytes`; `bytes=6-10` → 206 `bytes 6-10/39`; a suffix range → 206; unsatisfiable → 416 `bytes */size`; folder listing `{dirs, files:[{name,size}]}`, sub-listing, file metadata JSON, nested bytes inline, `dl=1` as attachment; a shared media file answers the share page at `""` to a request accepting `text/html` and its bytes as an attachment to any other, both with `vary: accept`, its bytes inline at `f` and as an attachment at `download`, and a shared file that is not media answers its bytes as an attachment at `""`; a non-hex, unknown or expired token; another domain's token → 404; `..` → 400; a missing file → 404; a removed shared folder is no longer served; the share page renders a hostile folder or file name as text; a `User-Agent` naming a link-preview fetcher with `Accept: */*` gets the page; the page's `og:image` is the absolute `preview` URL built from the forwarded headers, else `Host` and the listener's scheme; `preview` answers a stored image as `image/jpeg`, and the generic PNG for a folder, a PDF, a share without one on a server without a thumbnailer, and a stored image above the cap; with a thumbnailer, the first `preview` of a video share stores a JPEG within the size cap and the second answers it without making another.
- Preview images on a listener: never listed; read or written only through a route of the manifest's domain; a write refused when it is not a valid preview image: above the byte cap, longest side other than `SHARE_PREVIEW_SIZE`, shortest side below `SHARE_PREVIEW_MIN_SIDE`, not a JPEG, a truncated segment, an arithmetic or lossless frame; a stored invalid image answered as the generic one; deleted after the manifest by revocation; left by the age rule of expiry.
- Share logo: a folder share's `preview` answers the domain's logo when it has one, else the generic image, and a shared picture keeps its own preview; the option is refused with `shares` off, on a peer's links, and for a missing, oversized, undersized or non-PNG file; the member's copy is written once, again only on a change, retried after a failure, and deleted when the option is unset.
- Site shares: with a sites root, `""` publishes the folder once and answers 302 to `<sites URL>/<token>/` with `cache-control: no-store`, and a second request redirects without publishing; a link-preview fetcher gets the share page; every file is published at its path, byte-exact, a symlink and `.tsync-ext` are not, and the bucket objects carry `cache-control: no-cache` and the script and stylesheet types; a publication interrupted after some files resumes without rewriting them, and the site record exists only once every file is there; a revoked or expired token's request removes `<token>/` and answers 404 or 410; the sweep removes a site whose manifest is gone and keeps one whose manifest is on a store that cannot be read; without a sites root, a site share is served as a folder share.
- ZIP: `download` streams an archive with no content length whose members are rooted at the folder's name (`<domain>/` for a whole-domain share), directories included; `unzip -t` accepts it and extraction is byte-exact.
- `prepare` and `progress` of a folder share answer `{"state":"ready"}`.
- Nothing the listener does writes local domain state: serving a share, a put or a watch leaves the mirror, chunk cache, staged tree and sync state untouched; deferred work lands in the owner's inbox.
- GC: during a run, a chunk only in the space being collected is readable through the listener, and a log entry or a manifest written through it naming that chunk promotes it; a log entry or a manifest naming a chunk the main lacks is refused 409 `missing_chunks` with the key.
- Status: every status endpoint answers 401 unless signed; control-socket `stats` equals `/api/v1/stats` for a secret opening every domain; the text report snapshot; secrets masked; `/stats` refuses unsigned and wrong secrets and counts them; a secret opening one domain sees only that domain; totals states (not asked, counting, estimate, exact, served stale, refreshing, error); `/domains` unsigned 401, wrong 401, signed lists the domain with `readOnly`.
- Pushes: without the `push_*` options, `/push-register` answers 404; with it, a registration survives a restart; a won log entry by one client pushes once to every other registered client of the domain and not to its author; ten entries won within `push_coalesce` push once at the interval's end; a 410 drops the registration; an expired registration is dropped; against a stub APNs, the request carries the headers, body and a JWT that verifies with the key's public half; a `push_key` readable by others, or on a build without push, fails startup naming the option.
- Uploads: a domain without `uploads` answers `/upload-limit` 404 and a signed creation 404; `OPTIONS /upload` answers 501 when no domain takes them, else 200 with `Upload-Limit`; a creation with an expired, too distant or wrong signature is 401 before its body is read; a creation answers 104 with a relative `Location` before 201, and the file is in the domain with its creation time; a creation cut halfway, then `HEAD` and `PATCH` from the offset, commits the whole file byte-exact, also across a listener restart; a `PATCH` at a wrong offset is 409 with the right one; the same upload sent twice commits once; a new file at a path holding other content is 409 `exists`; a write again with the current `base` replaces the file, and with a stale one leaves it and answers the aside path; past `max_uploads` a creation is 503; an idle incomplete upload is gone after `upload_resume_ttl`; with the owner stopped, the commit is 503 and a 0-byte append after it is back commits; nothing is written under the mirror or chunk cache by the listener.
- Control socket: bad JSON, non-object JSON, unknown action, empty action → `invalid`; `stop` answers `{"ok":true}`, requests stop once, and leaves the connection open.

---

## A16. Rationale (do not undo)

1. **Re-export the composite store, not the checkout.** A client runs its own core; the server stays stateless apart from watch gates, and applies replicas, backfills and health transparently.
2. **Route by first key, then confine every key.** Without the all-keys check one domain's secret reaches another's objects on a shared bucket.
3. **Four roots per domain.** A route matching only `tsync/<d>/` answered every corruption listing as unserved.
4. **409 for permanent failures**: a failure waiting will not clear costs one request, not a retry ladder.
5. **One watch per cursor, dropped with its last waiter; read on arrival.**
6. **Gate data, not metadata; 503 past a bounded queue.**
7. **children-multi decided from listed sizes before reading**, so one huge folder cannot swell an answer.
8. **Domain settings not chained; `verified` and `max-concurrency` chained**: the settings a listener states are this domain's config; a claim about verification is what the store behind can back; the bound is set by the slowest participant.
9. **`share-url` answers `{"self":true}`**: behind TLS termination the server cannot know its public URL; the client knows the one it reached.
10. **A preview image is made wherever the media helper is installed, and never required.** The creator usually has it and the resources; a small server or a cloud function may have neither. Running it as its own process keeps FFmpeg's libraries out of every long-lived process, and a decoder fed an untrusted file out of the daemon. Reading through the link fetches only what the decoder seeks, so an online-only file and a server's remote store cost a few chunks, not the file.
11. **Shares served from the store, not the mirror or a local cache; one predicate for "who serves shares"** for both manifest writes and `/s/` reads. The store server owns no domain state.
12. **One listener per host**: every http-proxy binding shares one port, so conflicting listener options are a startup error.
13. **A site share is a published copy on an origin of its own, not pages served through `/s/`.** A shared site needs its scripts, which a listener's origin can only allow by giving them the status page. A copy served as static files needs no tsync code per request on a host with a static file server, and only a thin one in front of a bucket.
