# Object stores: the shared shell, transport and bucket-side functions

What the `s3` and `gcs` drivers share:

- the shell that turns a handful of bucket verbs into the full [store contract](../06-backends.md);
- the transport rules and the probe that confirms a bucket's function;
- the bucket-side functions deployed beside a bucket: the verify function, triggered by the bucket's own object-created notifications, which checks chunks and executes whole-store verification and collection delete requests ("the bucket is the queue"); and the share function, which serves share links.

The request objects and the function's handling of them are backend formats: existing deployments keep working, and this file specifies what every deployment MUST do. Byte formats of request and marker objects are [02 §2.13](../02-remote-model.md#213-corruption-marker-verify-job-discard-job).

Per-driver wire details: [s3.md](s3.md), [gcs.md](gcs.md). Implementation notes: [../ocaml/backends/s3.md](../ocaml/backends/s3.md).

---

## 1. Layering

```
contract operations (keys)          ← composite, domain logic
        │  shell: everything bucket-generic
        ▼
bucket verbs                        ← s3 / gcs driver: wire, authentication, status interpretation
        │
        ▼
HTTP (01 §10)                       ← pooled connections, stall detector; admission per attempt (06 §6)
```

A driver supplies only the verbs of §2.1, its share URL and its breaker cell. The shell answers everything else identically for every bucket.

## 2. The shell

### 2.1 Verbs a driver supplies

| Verb | Obligation beyond the contract operation it backs |
|---|---|
| `put(key, data)` | One request; atomic at the service. |
| `put_if_absent(key, data)` | One request with the service's "no live object" precondition. Precondition failed → read the holder and answer `Held`, or `Won` when the holder is byte-identical ([06 §3.3](../06-backends.md#33-put_if_absent)). |
| `put_if_unchanged(key, data, expected)` | One request with the service's precondition on the expected version, or on no live object for `none`. Precondition failed → `Changed` ([06 §3.11](../06-backends.md#311-put_if_unchanged)). |
| `get`, `get_opt` | 404 → ABSENT or `none`. |
| `get_range(key, offset, length)` | The service's range read (`Range: bytes=offset-(offset+length−1)`). 416 (range not satisfiable) on an existing object → an empty body. The answer is checked against the requested range and the service's reported `Content-Range`. |
| `head_opt` | `{key, size, last_modified, etag, checksum}`, the checksum the service keeps where the driver's file says it keeps one. |
| `delete` | Honest existence result. |
| `delete_multi` | Pages of at most 1000 keys, sent in order, stopping at the first failed page; per-key codes mapped per [failure-model §4.2](../algorithms/failure-model.md#42-http-object-stores). |
| `copy(src, dst)` | Either a server-side copy, or `get` then `put`. Either way every body sent upstream is admitted. |
| `list(prefix, max_keys?)` | Entries as `head_opt`'s. Flat and recursive; follows pagination to the end, or until `max_keys` entries are held; the shell sorts by key, truncates to `max_keys`, and omits names that are not valid keys. |
| `share_url()` | From configuration. |

### 2.2 What the shell answers itself

| Contract member | Shell behaviour | Why |
|---|---|---|
| `fast_read` | `false` | A range costs the same round trip as a whole object. |
| `local_path` | none | No filesystem access. |
| `get_many`, `list_many` | not declared | No native multi-read. The generic batcher fans out `get_opt`. |
| `compute_checksum(key, algo)` | `head_opt`; the entry's checksum when it is of `algo`, else `get` and hash the body | The service's checksum costs one metadata request, never a retrieval; the body moves only when the service keeps none. |
| `locality` | `Remote` | Every byte is behind the service. |
| `watch(key, last_seen)` | sleep WATCH_INTERVAL, then return | Buckets offer no change notification a client can wait on. The caller re-reads. |
| `capabilities(prefix)` | `{share_url = driver's; chunk_size = none; max_concurrency = none; verified = function_confirmed; gated = false}` | `verified` only once the function is confirmed deployed (§3). |
| `bucket_functions` | `true` | Every bucket can run the function; the domain owner confirms one is deployed (§3) before writing discard requests, and a request is durable once its `put` returns. |

Request objects are written through the driver's `put`, and so are admitted and counted like any upload.

## 3. Confirming the bucket-side function

A store claims `verified` only after it has evidence that the verify function is deployed on its bucket, and a domain owner writes verify and discard requests to it only after the same evidence. Whole-store verification is one empty verify request per shard (4096), every shard and not only populated ones: learning which exist costs more listings than empty requests cost invocations. Every object-store driver SHOULD support the function wherever its provider can run one: without it, a collection deletes each chunk with its own request ([06 §3.8](../06-backends.md#38-optional-operations)), and once it is confirmed a collection's deletions MUST use it. A bucket without it (a manual setup, an S3-compatible provider, a notification the operator never wired) otherwise claims checks nobody runs and accepts deletes nobody executes.

**The probe.** An empty collection delete request, at a reserved run name of its own, `0` followed by twelve random hex digits (`<probe>` below), and shard `000`:

1. Put `tsync/gc-jobs/<domain>/<probe>/000` with an empty body. An empty request names no keys, so a deployed function deletes nothing and removes the request.
2. Read the request's metadata every PROBE_POLL until it is gone, for at most FUNCTION_PROBE_WAIT.
3. Gone → the function is confirmed. Still there → it is not: delete the request and record the store as unconfirmed.

**Rules:**

- The probe runs only on a store the domain writes (a main or a copy), only with the write guard satisfied ([replication §4.9](../algorithms/replication.md#49-write-guard)), and at most once per FUNCTION_PROBE_VALIDITY per store and domain, except that a confirmation in its last day is renewed by a fresh probe, so a running owner never sees one lapse.
- One probe of a store runs at a time in a process, and a probe asked for while one runs answers with its outcome. Clients sharing a bucket probe it independently: each probe has its own request, so one that gives up deletes only its own, and no other reads that deletion as consumption. A prober removes its own probe request; one left behind by a prober that died is deleted by re-delivery ([gc §5.7](../algorithms/gc.md)) once it is older than twice FUNCTION_PROBE_WAIT, and re-delivery otherwise skips reserved run names. A listing of pending requests leaves probe requests out.
- The outcome, with its time, is saved in the owner's local state. Until a confirmation younger than FUNCTION_PROBE_VALIDITY is known, the store answers as unconfirmed.
- A reserved run name is older than any real collection, so it never collides with a real request.
- The probe proves that the function is deployed and triggered for objects under `tsync/`. A deployment MUST trigger it for every object created under `tsync/` (§5.1), so the same evidence covers chunk checks and verification requests.

## 4. Transport

- The HTTP discipline is [01 §10](../01-core.md#10-http-request-discipline): pooled keep-alive connections, one redial for a connection that proved dead before the request left, a stall timeout on the monotonic clock, credentials computed inside it.
- **Stall timeout** is STALL_TIMEOUT (recommended 60 s). It MUST be at least the uplink governor's, since the in-flight window is sized from it ([algorithms/uplink-governor.md](../algorithms/uplink-governor.md)). Every stall is counted on the store's timeout tally.
- **Addresses.** Both IPv4 and IPv6 addresses of the endpoint are tried.
- **TLS** as [security §9](../algorithms/security-model.md#9-tls): verified HTTPS to every non-loopback endpoint.
- **Failure kinds** as [failure-model §4.2](../algorithms/failure-model.md#42-http-object-stores), by status and service error code, never by whether an error body parses. A LOAD failure carries the answer's `Retry-After`, which the ladder honours ([01 §7](../01-core.md#7-retry-ladder)).
- **Verb pattern.** Every verb is one run of the retry ladder with the store's breaker cell. Inside an attempt, a TRANSIENT outcome is raised so the ladder retries it; anything else is returned for the verb to interpret (404 by verb, 412 in a conditional create). Per-key bulk-delete refusals are raised after the ladder, not retried inside it: the caller decides whether to repeat the batch.

## 5. The verify function

One function per bucket, triggered for every object created under `tsync/`. What a deployment MUST do:

### 5.1 Trigger and dispatch

- The trigger fires for every object created under `tsync/`. The function decides what each object is, in this order:
  1. a collection delete request (a discard job, per [02 §2.13](../02-remote-model.md#213-corruption-marker-verify-job-discard-job));
  2. a verification request (a verify job, per the same section);
  3. a chunk: the key has a corruption-marker key;
  4. anything else: ignored, reading nothing.
- Events are at-least-once and unordered. A failed invocation is not retried by the trigger: a function that cannot read would otherwise retry every chunk forever. A missed chunk check is closed by the next whole-store verification. A missed request stays in the bucket, visible and re-deliverable.
- On a trigger that batches several objects in one event, each object is handled on its own, and one failure never abandons the rest.

### 5.2 Per-chunk check

1. Derive the marker key. None → nothing is read.
2. **Delete the marker first.**
3. Stream the body once through the chunk hash of [01 §3](../01-core.md#3-content-hashing-chunking-and-chunk-keys) and a byte count.
4. The hash equals the key's leaf → clean. Otherwise put the marker with `computed`, `size` and `at` ([02 §2.13](../02-remote-model.md#213-corruption-marker-verify-job-discard-job)).

Marker first because events are at-least-once and unordered: a stale "clean" over bad bytes is unrecoverable, while a spurious marker over good bytes costs one rewrite. The function's own marker writes trigger it again, and a marker has no marker key, so the loop ends.

### 5.3 Verification request

List the shard, run §5.2 on each chunk, then delete the request, **last**: a run that dies leaves the request in place as evidence, and re-queueing retries it.

### 5.4 Collection delete request

1. Read the body. Absent (a redelivery of a consumed request) → nothing to do.
2. Keep the keys that have a marker key **and** start with `tsync/<d>/chunks/`, so that one domain's request cannot reach another's. Log the others, which are never retried.
3. List `tsync/corrupted/<d>/` once, and keep the markers that accuse a kept key.
4. Bulk-delete the kept keys and those markers. Absent keys are success. Any other refusal → log it and **leave the request in place**. Otherwise delete the request, **last**.

The client puts back any deleted chunk the main still holds once the request is gone ([replication §4.8](../algorithms/replication.md#48-deletions-on-copies-outside-the-worker)), so the function needs no knowledge of the main.

**Re-delivery** of an outstanding request (rewriting it with only the keys still absent from the collected main, or deleting it when none remain) is [gc §5.7](../algorithms/gc.md#57-deletion-on-copies); a rewrite raises a fresh notification.

### 5.5 Deployment requirements

What is deployed beside a bucket (the trigger, the function's identity and permissions, its limits, the bucket's settings and lifecycle) is owned by [11 — Store infrastructure](../11-infrastructure.md). Two of its rules follow from this file's formats:

- Markers and requests sit beside the domains (`tsync/corrupted/<d>/…` rather than `tsync/<d>/corrupted/…`) because notification filters and permission conditions take one literal prefix, so one prefix has to cover every domain.
- A request under `tsync/gc-jobs/` is the only record of a delete promised and not yet made, which is why [11 §9](../11-infrastructure.md#9-lifecycle) lets no lifecycle rule expire it.

## 6. The share function

A function deployed beside a bucket MAY serve the bucket's share links; its URL is the driver's `shareUrl`, and a link is `<shareUrl>/<token>`. It is a share server, and every rule of [security §6](../algorithms/security-model.md#6-share-capabilities) and [§13](../algorithms/security-model.md#13-html-and-browser-facing-output) applies to it. In particular:

- It serves a manifest only if it is valid ([data-model/backend §2.18](../data-model/backend.md#218-share)), and its `key` or `folderId` lies within the manifest's `domain`.
- It resolves every name inside a folder share through that domain's folder namespaces, applying the anchor rule ([data-model/backend §6.2](../data-model/backend.md#62-what-readers-see-mid-projection)), and stops serving a folder share once the folder is removed.
- Pages are built by single-pass, escaped templating.
- A pending share is answered as [http-proxy §A9.10](../frontends/http-proxy.md#a910-pending-shares). The function is deployed apart from the hosts that write shares, and an older one ignores `pending`: it MUST be deployed first.
- Its routes and its share page are those of [http-proxy §A9.3](../frontends/http-proxy.md#a93-routes) and [§A9.6](../frontends/http-proxy.md#a96-share-page), without the `/s` prefix: a shared media file opens the page in file mode, unless it is above the share ceiling, which is refused before any page.
- A file of more than 10,000 chunks is refused as too large, and a folder archive of more than PART_MAX × PART_COUNT_MAX bytes, about the largest object a provider stores (§6.1). Nothing else has a size ceiling: a file is assembled by the bucket, and a folder archive is built in the bucket ahead of its download.
- Downloads are redirects to presigned URLs that expire within the share presign TTL and never after the share. Through `p/`, an HLS playlist is the exception: it is answered whole, up to 1 MiB; above, it is refused as too large before anything is assembled. A player resolves a playlist's relative URIs against the URL it finally read, which a redirect would move into the bucket.
- The bucket answers cross-origin reads ([11 §7](../11-infrastructure.md#7-share-function)), since the share page's HLS player fetches segments by script through these redirects.
- Its `preview` route is [http-proxy §A9.8](../frontends/http-proxy.md#a98-preview-image) without a thumbnailer: it answers a stored preview image, else the domain's logo from `tsync/<domain>/share-logo`, else the generic one, and the page's `og:image` always uses `https`.
- A token-keyed cached archive is rebuilt once older than `share_archive_max_age` ([data-model/backend §2.19](../data-model/backend.md#219-share-artifact-cache)).
- Its grants are those of [11 §7](../11-infrastructure.md#7-share-function): read on the bucket, and write to the share cache only, and to the sites bucket when there is one.
- **Site shares** ([http-proxy §A9.9](../frontends/http-proxy.md#a99-site-shares)): its sites root is the store's **sites bucket**, and its sites URL `https://<sites domain>` ([11 §7](../11-infrastructure.md#7-share-function)). A store without a sites bucket serves a site share as any other folder share.
  - **Publishing.** Each file is assembled and copied into the sites bucket inside the provider, so no file's bytes pass through the function. A publication builds nothing in scratch space and resumes across requests.
  - **Two hosts, one function.** It tells them apart by the host a request reached it by. On the share URL's host it answers the routes above; on the sites domain, only static serving (http-proxy §A9.9), and any other request there is 404.
  - **The record.** There is one sites bucket per store, and removing a site removes its record after it, so the record alone says the copy is there. A request for a share that is gone removes its site when its record is present, which costs a token never published one read; a copy left without its record is the sweep's.
  - **Static serving.** Every request on the sites domain loads its share first, as §A9.2; a share that is gone has its site removed and is answered 404 or 410. Then an HTML page (the index page included) up to SITE_PAGE_MAX_BYTES is answered whole from the sites bucket, with `cache-control: no-cache` and `referrer-policy: no-referrer`, so the page and its relative links stay on the sites domain. Any other file, or a larger page, is a 302 to the object at the sites bucket's own HTTPS endpoint, whose public reads never expire, so a long recording still seeks after any presign lifetime.
  - The sweep is the provider file's: a schedule invoking the function through no public endpoint, or a lifecycle rule of the sites bucket deleting each object once the expiry its publication gave it has passed.

### 6.1 Folder archives

The function serves a folder's archive as a download like any other: a redirect to its **archive**, the share's download artifact `tsync/shares/cache/D/<token>.data` ([02 §2.14](../02-remote-model.md#214-share-manifest-json-and-share-artifacts)). It builds that archive in the bucket before any of it is downloaded, as a **build** that runs over as many requests as it needs, each one call of the function: no call's time limit or scratch space bounds an archive, and the visitor's download is the bucket's, with a length and ranges.

**The archive** is the one [http-proxy §A9.7](../frontends/http-proxy.md#a97-zip-of-a-folder) streams, byte for byte: the members of its walk, in its order, in the format of [01 §13](../01-core.md#13-streaming-zip64-archives). Its members are listed when its build starts: the archive is the folder as it was then, until it is rebuilt ([data-model/backend §2.19](../data-model/backend.md#219-share-artifact-cache)).

**Routes**, for a folder share, in addition to those of §6:

| sub | answer |
|---|---|
| `download` | the archive present → 302 to it. Otherwise the request **takes the build in hand** (below) when it may, and answers the 302 once the archive is complete; a request that may not, or whose call reaches its time margin first, answers 503 `archive not ready` with `retry-after: <BUILD_RETRY_AFTER>`. |
| `prepare` | takes the build in hand when it may, then answers the **progress**. |
| `progress` | the progress, at once. It never works on the build. |

**Progress** is a JSON object:

| `state` | when | other fields |
|---|---|---|
| `ready` | the archive is present | |
| `building` | a build checkpointed within BUILD_STALE | `done`, `total`: bytes of the archive written and in all; both absent while its members are listed |
| `idle` | no build, or one whose last checkpoint is older than BUILD_STALE | `done`, `total` when known |
| `failed` | the build failed for a reason another would meet again | `error`: one sentence for the visitor |

**Taking the build in hand.** A request may work on the build when there is no build record (02 §2.14), when the record's last checkpoint is older than BUILD_STALE, or when the record says the build failed; for a failed build it starts a new one. A build record checkpointed within BUILD_STALE belongs to the request that wrote it, and another request leaves it alone.

**Starting** a build:

1. Draw a **build id**: 16 random bytes, as 32 lowercase hex characters. Write the build record, its phase `listing`.
2. List the members as http-proxy §A9.7 does, rewriting the record at least every BUILD_CHECKPOINT, however many children one folder has. More than SHARE_ARCHIVE_MAX_MEMBERS members, or a listing still running once less than BUILD_MARGIN of the call is left, fails the build (`too many files to put in one archive`): a listing is not resumed.
3. Write the **member list** as the build object `members`: each folder by its name; each file by its name, its manifest's size, modification time, chunk size and chunk keys.
4. Lay the archive out from the list: each member's header, data and descriptor offsets, the central directory's offset, and the total size T. The **part size** S is the smallest multiple of 1 MiB that is at least PART_MIN and cuts T into at most PART_COUNT_MAX parts; an S above PART_MAX fails the build (`this folder is too large to put in one archive`). Write the record, its phase `parts`, its next part 0.

**Parts.** Part n is the archive's bytes [n·S, min((n+1)·S, T)), written as the build object `<n>`. A worker produces the parts in order from the record's next part, reading each file's data from its chunks and carrying its CRC-32 as a running value, so it can begin at any part boundary given the CRCs of the members before it and the running CRC of the member that boundary splits. A part depends on the member list alone: two workers of one build write the same bytes under the same name. A worker holds at most PART_BUDGET of parts in flight, and at least one, so its memory stays bounded however large S is.

**Checkpoints.** At least every BUILD_CHECKPOINT, and before it stops, a worker reads the build record, then rewrites it with the next part whose predecessors are all written, the CRC of every member whose data ends at or before that part's start, and the running CRC of the file whose data that start splits. It stops without writing when the record names another build id, or has gone; it stops and deletes its build objects and the record when the share is gone or its folder removed.

**Time.** A worker stops at a part boundary once less than BUILD_MARGIN of its call's time is left, checkpoints, and answers. That last checkpoint is written as already older than BUILD_STALE, so the next request resumes the build at once.

**Finishing.** Once every part is written, the bucket joins them in order into the archive, inside the provider, as it assembles a file ([11 §7](../11-infrastructure.md#7-share-function)); then the build objects are deleted, and the record last. A join is not started with less than BUILD_MARGIN plus BUILD_JOIN_PER_PART for each part left: the record says every part is written, and the next request joins them. While the bucket joins, the worker keeps checkpointing the record, so no other request starts a join. A worker that finds the archive present at any point is done.

**Failures.** A file whose chunk is missing fails the build (`a file of this folder could not be read`): the record keeps its phase `failed` and the sentence, and its build objects are deleted. A worker writes `failed` only while the record names its build id; otherwise it deletes its own build objects alone. Any other error ends the request with the record released as at a time stop and its `errors` count raised by one; the next request resumes from the last checkpoint. A checkpoint that advanced the next part, or listing finished, resets the count; BUILD_ATTEMPTS in a row fail the build (`this folder's archive could not be made`). A build whose record or objects have gone (the cache was cleared, retention ran) starts over.

## 7. Parameters

| Parameter | Recommended | Meaning |
|---|---|---|
| WATCH_INTERVAL | 2 s | Shell watch sleep ([06 §3.7](../06-backends.md#37-watch)) |
| STALL_TIMEOUT | 60 s (≥ the governor's) | Silence before an attempt fails |
| FUNCTION_PROBE_WAIT | 180 s | How long a probe request may take to be consumed |
| PROBE_POLL | 5 s | Probe request polling period |
| FUNCTION_PROBE_VALIDITY | 7 days | Age after which a confirmation is renewed |
| PART_MIN | 16 MiB | Smallest part of an archive build (§6.1); at least every provider's smallest multipart part |
| PART_MAX | 512 MiB | Largest part of an archive build; with PART_COUNT_MAX, about the largest object S3 or GCS stores |
| PART_COUNT_MAX | 10,000 | Most parts of one archive; the most parts a provider's join takes |
| PART_BUDGET | 1 GiB | Most bytes of parts a worker has in flight, beyond the one it fills; at most 4 parts |
| SHARE_ARCHIVE_MAX_MEMBERS | 100,000 | Most members of one folder archive |
| BUILD_CHECKPOINT | 10 s | Longest a working build goes without rewriting its record |
| BUILD_STALE | 60 s | Age of a build record's last checkpoint past which another request may take the build in hand |
| BUILD_MARGIN | 60 s | Time left in a call below which a build stops at the next part boundary |
| BUILD_JOIN_PER_PART | 20 ms | Call time a join is expected to take per part, kept back beyond BUILD_MARGIN |
| BUILD_ATTEMPTS | 3 | Requests in a row ending in an unexpected error, with no advance, after which a build fails |
| BUILD_RETRY_AFTER | 10 s | `retry-after` of a `download` answered before its archive is ready |

## 8. Conformance

- The chunk hash computed by the function equals the client's on the golden vectors; a streamed hash equals the one-shot hash, and the size comes from the same pass.
- Request keys parse, and malformed ones are refused. A request is never mistaken for a chunk.
- Marker lifecycle: a good chunk gets no marker; a scrambled one is filed with the hash computed; a good rewrite clears it; a manifest is never read; a marker never earns one; domains are separated; large bodies are handled.
- A verification request sweeps its shard and is then removed; an empty shard's request is removed.
- A delete request drops its chunks and their markers, refuses keys of other domains and non-chunks, and a redelivery is a no-op; a refused key leaves the request in place.
- An empty delete request is consumed without deleting anything (the probe).
- A store whose bucket has no function answers `verified = false`, its owner records it unconfirmed and sends it no verify or discard request, and no probe request is left behind; with the function, it answers `true`, a whole-store verification writes 4096 shard-named requests, and a discard request carries exactly its keys.
- The share function refuses a manifest naming another domain's key or folder, stops serving a removed folder (stops building its archive, and removes its published site on the next request to it or sweep, keeping it while the folder cannot be read), treats a disowned or unanchored folder marker as absent on every route, omits the reserved root name from a root share's listing, lookups, archive and site, escapes a folder name holding `</script>`, answers the share page for a shared media file to a request accepting `text/html` or from a link-preview fetcher and a download to any other request or for any other file, answers `preview` with the stored image, else a valid domain logo, else the generic one, answers an HLS playlist asked through `p/` with its bytes, one above 1 MiB with 413, and any other file there with a redirect, and rebuilds an archive older than `share_archive_max_age`. A folder archive (§6.1) equals, byte for byte, the one http-proxy §A9.7 streams for the same folder; one built over several calls, each stopped at its time margin, equals one built in a single call; a part written twice by two workers of one build is the same bytes; an archive past PART_MAX × PART_COUNT_MAX, a listing out of time, and BUILD_ATTEMPTS unexpected errors in a row each fail the build, while errors between advances do not; a join is not started without its time, and keeps its record fresh; a replaced worker's failure leaves the newer record; a worker finding its share gone leaves no build object; a `download` before the archive is complete answers 503 with `retry-after`, and a 302 once it is; `progress` reports `building` with `done` growing to `total`, `idle` once BUILD_STALE has passed without a checkpoint, `ready` once the archive is present, and `failed` with a sentence for a folder holding a file whose chunk is missing or more than SHARE_ARCHIVE_MAX_MEMBERS members; a request finding a build checkpointed within BUILD_STALE does not work on it; a worker stops when the share is revoked or another build replaced its record; a finished build leaves the archive and no build object. With a sites bucket, it publishes a site share there and redirects to the sites domain, which answers a page whole, a folder by its index page and any other file by a redirect to the bucket, and refuses every share route; a request for a revoked site removes it; without one, it serves a site share as a folder share.
- Transport: a slow but flowing answer is not a stall; a stall is measured from the last byte; 429 and throttling 503 are LOAD, other 5xx LINK, 403 REFUSED, whatever the error body.
