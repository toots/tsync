# Security model

This file owns who tsync trusts, for what, and every mechanism that enforces it. Each mechanism is stated once here; the files that implement a mechanism link to the section. Formats stay with their owners: the key and domain-name grammar in [01-core](../01-core.md), backend byte formats (share manifests included) in [02-remote-model](../02-remote-model.md), the http-proxy wire in [backends/http-proxy](../backends/http-proxy.md), the IPC contract in [07-daemon-cli](../07-daemon-cli.md). Failure kinds are those of [the failure model](failure-model.md).

OCaml notes: [ocaml/algorithms/security-model.md](../ocaml/algorithms/security-model.md).

---

## 1. Actors and trust boundaries

| Actor | Holds | Trusted for |
|---|---|---|
| **Owner user** | The local account running tsync: config, secrets, local state | Everything on this host's tsync state. |
| **Local client** | The same account's CLI, tray, file-manager plugin, app | What the owner user may do. A **sandboxed** client (the macOS File Provider extension) is trusted only for the paths its sandbox grants (§7). |
| **Other local users** | Accounts on the same host | Nothing, unless a mount explicitly grants them read access (§8). |
| **Domain writer** | Write credentials to a domain's store, or the http-proxy secret of that domain | The whole content and metadata of that domain. Writers of one domain trust each other completely (§3.2). |
| **Proxy client** | One domain's http-proxy secret | That domain's objects on that listener, and nothing else: not other domains, not the listener host's files, not other domains' shares (§4, §5). |
| **Share recipient** | A share link | Reading one file or one folder of one domain until the link expires or is revoked (§6). |
| **Storage provider** | The bucket, disk or NAS | Durability and access control of the objects. It sees plaintext, but for vault records (§3.1). |
| **Network** | Any path between a tsync client and a store or listener | Nothing. |
| **Anonymous internet** | Reach to a listener's port | Fetching the status login page and share links; nothing else (§4.6, §11). |

Trust boundaries, each an enforcement point in this file:

- B1. Listener socket: anonymous network ↔ http-proxy server (§4, §10, §11, §12).
- B2. Route: one proxy client's secret ↔ another domain on the same listener (§5).
- B3. Store key ↔ host filesystem: a key naming an object ↔ a path on this machine (§5.3).
- B4. Share token ↔ domain (§6).
- B5. Local socket: another local account or a sandboxed client ↔ the owner process (§7).
- B6. Mount: other local users ↔ the owner's files (§8).
- B7. Wire: the network ↔ requests and answers (§9).
- B8. Secrets at rest: config and platform backups ↔ anyone who reads them (§10).

---

## 2. Assets

1. Domain content and metadata: file bodies, names, folder structure, versions, the log.
2. Credentials: store credentials, http-proxy secrets, share tokens.
3. The listener host's filesystem outside its stores.
4. Local state: mirror, staged bodies, chunk cache, sync state (before-values, position), queues. Staged bodies are the only copy of content not yet on the main.
5. Operational information: status reports, domain names, traffic, backend settings.
6. Vault contents: extension records (one-time-password seeds, website and app passwords,
   passkeys' private keys), each domain's vault key K, its secret key and its passphrase ([vault](../extensions/vault.md)).

---

## 3. Threat model

### 3.1 Non-goals

- **Confidentiality from the storage provider.** Objects are stored in plaintext. Whoever administers the bucket, disk or NAS can read every file, name and log entry. Encryption at rest is the provider's or the volume's. The one exception is vault records (§3.2): their bodies are encrypted, though their number, sizes and times are not hidden.
- **Integrity against a domain writer.** A holder of write access to a domain can replace, delete or corrupt anything in it, including version history. tsync keeps conflicted copies and versions against *accidents*, not against a hostile writer. In particular the main checks nothing about the entries appended to its log: that every client creates an entry only from the head, with a batch, is an assumption of the protocol (A5, [change-algebra.md §1](change-algebra.md#1-setting)), not something tsync enforces. A writer that breaks it can commit any tree.
- **Chunk keys as a security property.** Chunk keys are two seeded 64-bit non-cryptographic hashes ([01-core](../01-core.md)). They detect accidental corruption and drive deduplication. An adversary with write access to the store can craft colliding content and poison deduplication for every writer of the domain. Nothing in tsync MAY rely on a chunk key to authenticate content against an adversary.
- **Replay of a captured request within the freshness window** (§4.2) by a party that can read requests on the path. TLS (§9) is what keeps requests from being captured.
- **Availability against a network attacker.** A party that can reach the listener can use its bounded resources (§11). Exposure is controlled by the bind address and the operator's firewall.
- **A compromised owner account.** Anything running as the owner user can read the config and act as tsync.
- **A user who alters tsync's own state by hand.** The cache root, the data directory and the objects under a store's `tsync/` prefix are written only by tsync. A person or a tool that deletes, moves or edits them outside tsync is outside the model: no mechanism is required to detect it or recover from it, and the result is unspecified. The integrity checks ([05 §4.10](../05-ops-config.md#410-integrity)) exist for damage and report what they find. What stays in scope is what happens to a well-intended user: crashes, power loss, a full disk, a failing link and a store that misbehaves ([failure-model](failure-model.md)); a local record that does not decode, which is set aside and reported, or logged and discarded ([durable-queue](durable-queue.md) §3.3, R6); the deletion of a set-aside file that status reports, which is how the user ends that report and the one change by hand that tsync asks for; and the loss of the chunk cache, which is disposable by design ([data-model/local-cache](../data-model/local-cache.md) §6).

### 3.2 What is relied on

| Property | Mechanism |
|---|---|
| Only holders of a domain's secret act on that domain through a listener | HMAC-SHA256 request authentication (§4) and domain confinement (§5) |
| A request or answer on the network is not read or altered | TLS with certificate and hostname verification (§9) |
| No key reaches outside its store's root or its domain | Key grammar validation at every boundary (§5) |
| A share grants exactly one domain's file or folder, for a bounded time | 128-bit random tokens, manifest validation, expiry, revocation (§6) |
| Only the owner account (and its clients' granted paths) reaches the owner process | Socket directory modes and peer-credential checks (§7) |
| Secrets are not readable by other accounts or copied off the device | File modes set at creation, backup exclusion, masking (§10) |
| Content served to a browser cannot script the listener's origin | Output escaping and sandboxing headers (§12, §13) |
| Vault records are read only by a machine its user unlocked, and a domain writer cannot make a machine encrypt under a key the writer chose | XChaCha20-Poly1305 under a random K; K wrapped by Argon2id of a passphrase the user chooses, keyed with a generated 128-bit secret key that never reaches the store; K kept only in the OS keystore or the owner's memory; a machine adopts only a K it unwrapped itself ([vault](../extensions/vault.md), §10.6) |

---

## 4. Request authentication (http-proxy)

The wire format is owned by [backends/http-proxy §3](../backends/http-proxy.md#3-authentication); this section states the security requirements it meets.

### 4.1 Signature

- Every request other than the unsigned ones (status login page, share links) MUST carry a timestamp and an HMAC-SHA256 signature keyed with the domain's secret, over the method, the canonical request target, the timestamp and the SHA-256 of the body. The canonical encoding is specified byte-exactly in the wire file so any language can sign and verify.
- The signature binds every parameter: range offsets, conditional-create flag, watch parameters, listing prefixes, copy source and destination. A parameter that changes behaviour MUST travel in the signed target or body, never in an unsigned header.
- Verification MUST compare in constant time and MUST refuse a signature of the wrong length or case.
- A failed verification MUST be indistinguishable, in status and body, from an unserved domain (§5.2), so an unauthenticated prober cannot enumerate domain names.

### 4.2 Freshness and replay

- The server MUST refuse a request whose timestamp is not a decimal integer or differs from its clock by more than `max_clock_skew` (300 s; MUST NOT exceed 900 s). The timestamp is checked before the body is read (§11).
- There is no nonce. Within the window an identical request can be replayed by whoever observed it. The protocol keeps this harmless in two ways: TLS (§9) keeps requests from being observed on the path, and every operation is idempotent for a given request. A replayed mutation can still undo a later write by another request inside the window; this is accepted only because observing the request requires breaking TLS or controlling an endpoint. On a cleartext local-network connection (§9) anyone on that network observes the request, and the operator who named such a host accepts that replay with it.
- A new non-idempotent operation MUST NOT be added to the protocol without a nonce and a server-side replay cache.

### 4.3 Answers

- Under TLS an answer's integrity rests on the connection and it is not signed.
- A client that reaches a server in cleartext (§9), loopback included so that one rule covers every `http://` URL, MUST ask for signed answers on every request, and MUST verify the signature of every answer except those a server cannot sign: the refusals it makes before authenticating (400, 401, 405, 408, 413, 414, 431) and the transient ones (429 and every status from 500). An answer whose signature is absent or wrong is CORRUPT, never its status: it fails at once, and is not retried as a lost connection would be. The exempt statuses only ever fail the request, as invalid, denied or transient, and carry nothing the client acts on, so forging one gains nothing that dropping the connection would not. A 403, a 404 and a 409 are not exempt: they name an absence, a read-only domain or a typed refusal that callers act on.
- The signature is an HMAC-SHA256 keyed with the domain's secret over the request's own signature, the status, the answer's `x-tsync-` headers and the SHA-256 of the body ([http-proxy §3.5](../backends/http-proxy.md#35-answer-signature)). The request's signature binds the answer to one method, target, timestamp and body.
- A server MUST sign every answer to a request it authenticated that asks for it. A refusal made before authentication is not signed: no secret is known yet. That includes the 404 of a path the server does not have, so over cleartext a missing endpoint reads as CORRUPT, not as a capability to fall back from ([http-proxy §10](../backends/http-proxy.md#10-peer-capabilities)); a server that signs has every endpoint of this specification.
- An answer can be replayed only to a byte-identical request signed in the same second.
- Signing gives integrity, not secrecy: in cleartext every request and answer is readable on the path.

### 4.4 Upload signatures

A whole-file upload ([http-proxy §5.7](../backends/http-proxy.md#57-whole-file-uploads)) is signed
when it is made and sent by the system when it chooses, so its signature differs from §4.1:

- It carries an expiry instead of a timestamp, at most `upload_max_lifetime` (30 days) ahead; a
  server refuses one past it or further ahead. The domain's secret is its only authority, as for any
  write.
- It does not cover the body, which its signer never holds. The body's integrity rests on TLS (§9).
  A host MUST NOT hand the system an upload for a cleartext server (§9): the system verifies no
  answer signature (§4.3), so neither the body nor the answer would be protected. Such a server is
  treated as one that takes no uploads, and the files go through the core.
- Within its lifetime an observed upload can be replayed. That is harmless because it can only
  carry the same bytes to the same path: committing content the path already holds writes nothing,
  and a new file meeting other content is refused.
- The resume URL's id is a capability for that one upload, as a share token is for its link (§6.1).

---

## 5. Domain confinement

### 5.1 Names

- Keys and prefixes ([01 §2.1](../01-core.md#21-store-keys-and-prefixes)), domain names ([01 §2.2](../01-core.md#22-domain-names)), leaf names ([01 §2.3](../01-core.md#23-leaf-names-and-logical-paths)) and folder ids ([01 §2.5](../01-core.md#25-folder-ids)) have their grammars in 01-core. Reserved domain names are refused there because a domain named like a sibling root (`shares`, `corrupted`, `verify-jobs`, `gc-jobs`) would alias another domain's roots or the share space.
- Every value in the table below MUST be checked against its grammar **where it enters**, before it is used to form a key, a path or a URL.

| Enforcement point | Checked value | On failure |
|---|---|---|
| Config load, every host | Domain names (reserved names refused, unique ignoring case); backend and frontend names used in local paths | Config refused |
| Every store operation, every driver | The key or prefix the operation is given | INVALID, before any request or system call |
| Every listing, every driver | Each listed name | Omitted from the listing with a warning; never mapped to a path |
| http-proxy server, before routing | Every key and prefix of every operation: object key, bulk list elements, `copy` source and destination, listing and capability prefixes, watch key | 400 |
| http-proxy client | Every key in a bulk answer | CORRUPT |
| Any reader of a store | Chunk keys from manifests; folder ids from markers, anchors and share manifests; keys in delete-job bodies; names in folder indexes | CORRUPT; the item is skipped, never used |
| Any reader of the log | Every command of an entry: folder ids, leaf names, content identities, manifest bodies ([03 §2.3](../03-journal-sync.md#23-commands)) | The whole entry is CORRUPT; it is never applied with a command dropped |
| Request handler (IPC) | Item references, leaf names, `staging` and `dest` paths (§7.3) | `invalid` / `denied` |
| Share server | Token; `path` components; manifest's domain, key and folder id (§6.3) | 400 / 404 |

A key read back from one store and written to another (mirror, backfill, replica, repair, garbage collection, import) is validated before the write. This is what keeps a hostile or damaged store from steering a write outside a domain or outside a local store's root.

### 5.2 Routes on a listener

- A route owns exactly its domain's five roots `tsync/<d>/`, `tsync/corrupted/<d>/`, `tsync/verify-jobs/<d>/`, `tsync/gc-jobs/<d>/` and its share cache `tsync/shares/cache/<d>/`, plus share manifests as in §6.4. Because domain names are validated, these roots are disjoint across routes. The share cache is served from the route's share store (http-proxy §A4.3).
- The server MUST check **every** key and prefix an operation names against the route selected by the first one, and refuse the whole operation if any is outside. It MUST NOT narrow a request to its permitted part.
- A request for a key under no served route MUST be answered exactly as a failed signature (§4.1).

### 5.3 Filesystem-mapped stores

A store that maps keys to files (the local driver, a NAS mount, any cache filed by key) MUST refuse any key that would resolve outside its root, independently of the checks above:

1. Lexically: a key with an empty, `.` or `..` segment, a leading `/`, a NUL byte or a platform path separator other than `/` is refused before any system call.
2. Physically: the driver MUST NOT follow a symbolic link at or below its root. It resolves beneath the root (an openat-beneath primitive that refuses links, or refusing symbolic links on every component it creates or opens), so a link planted inside the store cannot redirect a read or a write.

A key given to an operation that fails either check is INVALID; a listed name that fails is omitted (§5.1). Neither is ever ABSENT.

---

## 6. Share capabilities

The share operation surface is in [05-ops-config §4.11](../05-ops-config.md#411-share); the share entity, its validity and what it follows in [data-model/backend §2.18](../data-model/backend.md#218-share); the manifest bytes in [02-remote-model](../02-remote-model.md); serving in [frontends/http-proxy](../frontends/http-proxy.md). The rules below apply to every share server, including a cloud function serving a bucket's share links, and every share-creating host.

### 6.1 Token

- A token is 16 bytes from the platform CSPRNG, written as 32 lowercase hex characters. It is the only credential for the link.
- A token that is 1–31 lowercase hex characters: servers SHOULD serve it (meaning an ordinary link); creators MUST NOT produce it. Every token a creator writes, generated or caller-chosen, is 32–128 lowercase hex characters.
- Creating a share MUST NOT overwrite an existing manifest. A caller-supplied token is written with the store's conditional create, and a token already taken is refused with EXISTS unless the existing manifest is byte-identical; a store that cannot create conditionally refuses the caller-supplied token. A generated token cannot collide and MAY be written with a plain put.
- Tokens MUST NOT appear in logs above debug level, in status reports, or in listings served through a listener to another domain's route (§6.4).
- **Revoke** is an operation of its own: it deletes the manifest by token or URL, then the share's token-keyed artifacts in its domain's share cache.

### 6.2 Lifetime

- Every manifest carries an expiry. The default is `share_default_ttl` (7 days). A caller MAY choose a longer finite lifetime; there is no unbounded share.
- A manifest whose expiry is missing, non-numeric or in the past is expired (410). An expiry in fractional seconds: readers SHOULD accept it (meaning that instant); writers MUST write whole seconds.
- **Revocation**: deleting the manifest revokes the link at once for every server. A server-issued redirect to a presigned URL (cloud function) MUST expire within `share_presign_ttl` (5 min) and never after the share.
- Expired manifests and their cached artifacts are removed by retention ([gc.md §4.3](gc.md#43-shares)).
- A folder share grants the folder **as it is at each request**, later additions included, until expiry, revocation or removal of the folder ([data-model/backend §2.18](../data-model/backend.md#218-share)), except a site share, which grants the folder as published (§6.5).

### 6.3 A share never leaves its domain

A server serves a manifest only if it passes the validity rule of [data-model/backend §2.18](../data-model/backend.md#218-share) (version 1, a valid domain name, a file key inside that domain's manifest area, a valid folder id, or for a setup link a valid `sealed` payload per [setup-link §4](setup-link.md#4-sealed-manifest)) and, in addition, names a domain this server serves (on a listener: the domain of the route asked). Otherwise it answers as for a corrupt manifest (502) or, for another domain, an absent token (404).

Every name the share server resolves inside a folder share goes through that domain's folder namespaces on the store, applying the anchor rule ([data-model/backend §6.2](../data-model/backend.md#62-what-readers-see-mid-projection)): a disowned marker is absent, and a removed shared folder is no longer served. Nothing goes through a path or the local mirror. `path` components that are empty, `.` or `..` are refused (400). In a share of the domain root, the reserved name `.tsync-ext` ([01 §2.3](../01-core.md#23-leaf-names-and-logical-paths)) is absent: listings and archives omit it, and a path through it answers 404. A creator refuses a share at or below it, so a manifest naming one was not written by tsync.

### 6.4 The share space on a listener

Share manifests `tsync/shares/<token>` belong to no domain, so they are confined by content; the share cache is confined by name, each domain's to its route:

- **Write** (`PUT` of `tsync/shares/<token>`): the server MUST parse the body as a share manifest and accept it only if §6.3 holds for the route's domain and any manifest already at the key names the same domain. Otherwise 401.
- **Read and delete** of a manifest key: allowed only if the stored manifest names the route's domain; otherwise answered as a failed signature. Deleting an absent manifest is success (204).
- **The share cache** `tsync/shares/cache/<d>/` is a root of domain `d` (§5.2): only `d`'s route lists, reads, writes or deletes in it, and every name of an operation MUST lie in that one domain's cache. A cache key names a token, and a token is the link: confining the cache to its domain is what keeps one domain's clients from collecting another's links, or reading what they serve. A preview image is written only valid ([http-proxy §A9.8](../frontends/http-proxy.md#a98-preview-image)), checked before it is stored, and never by a copy; a site record is never written through a listener, nor copied: only a share server writes it, to its own store.
- A share-space key that is neither `tsync/shares/<token>` nor in a domain's cache, such as an artifact of the layout before caches had a domain (02 §2.14), belongs to no route: an operation naming it is refused. Readers SHOULD accept it; writers MUST NOT produce it.
- **Listing** the share space through a listener returns the route's own cache alone: never a manifest key, nor another domain's cache.
- Bulk operations MUST NOT name manifest keys; a bulk list containing one is refused whole (401).

A domain writer with direct store credentials can still write any share manifest in a bucket shared by several domains; such writers are mutually trusted (§3.1).

### 6.5 Published sites

A site share ([02 §2.14](../02-remote-model.md#214-share-manifest-json-and-share-artifacts)) is served as a copy of its folder, published by the share server under its **sites root**: a place served as plain files at a public base URL, the **sites URL** ([http-proxy §A9.9](../frontends/http-proxy.md#a99-site-shares)).

- **Origin.** The sites URL MUST be an origin of its own, answering published sites and nothing else: no share page, status page, store route or other service of the deployment answers on its scheme, host and port. A published page runs its own scripts, so on a shared origin it could read the status page, another share's page, or act on a listener with its viewer's browser. A share server that answers the sites URL itself (a share function) MUST load the share before answering each request there, so a revoked site's pages stop at once.
- **The token is the only credential.** A published file is readable only at a path holding its token: `<sites URL>/<token>/<path>`, and, for a sites bucket, the same path on the bucket's own endpoint, an origin that likewise answers published sites alone. The sites root MUST NOT be listable, and holds nothing but published sites. A sites root cannot always add a `Referrer-Policy`; a browser's default policy sends another origin only the sites origin, never the path that holds the token.
- **One origin for every site.** All the sites published at one sites URL share its origin, so one site's scripts can reach another's storage, and its pages given the token. Such sites are written by the domain writers of the stores behind it, who are mutually trusted (§3.1). An origin per site would need a host name per token.
- **What is published.** Every file of the folder, as resolved by §6.3, at its path below the folder. Symlinks and the reserved name `.tsync-ext` are not published.
- **Freshness.** Every published file carries `Cache-Control: no-cache`, so a cache in front of the sites root revalidates and a removed site stops being served.
- **Removal.** A published site whose share is absent or expired MUST be removed from the sites root:
  - at once, by the share server, when it is asked for the token and finds no live share; revocation asks it ([05 §4.11](../05-ops-config.md#411-share));
  - otherwise within `SHARE_SITE_GRACE` of the share's expiry, by a sweep of the sites root.

  Until it is removed, a published site stays readable by whoever kept its URL: revocation is immediate only once the share server is reached.
- Only the share server writes the sites root. A creator needs no right over it.

---

## 7. Local IPC access control

### 7.1 Socket directory and files

- The directory holding sockets MUST be created with mode 0700 by whichever process creates it first, and every process that binds a socket MUST verify before binding that the directory is owned by its own uid and grants no group or other access. A directory that fails the check is refused (the process does not serve), never silently repaired.
- A socket file MUST be created with mode 0600 (restrictive umask around bind).
- Directories holding local domain state (data dir, cache root, staged tree, queues) follow the same rule: 0700, owned by the owner uid, checked at open.
- On Windows, "mode 0700" and "0600" are a protected access list (no inherited entries) whose only entry grants the user full control, and "owned by its uid" is owned by its user SID. A process that binds a socket checks that the directory's owner is its own user and that no entry grants anyone else access. The folder holding the config, the data directory and the cache root (`%LOCALAPPDATA%\tsync`) carries that list itself, so the config inherits it.

### 7.2 Peer credentials

On every accepted connection the server MUST read the peer's credentials from the kernel and refuse the connection unless the peer uid equals its own (on Windows: it reads the peer's process id from the socket, opens that process's token, and compares the token's user SID with its own). File modes alone are not relied on: a directory created by another program or a misconfigured service may be wider.

### 7.3 Paths passed over IPC (confused deputy)

Some clients are less privileged than the owner process (the sandboxed macOS extension; any future sandboxed client). A request may carry file paths (`staging` for a write adopted by rename, `dest` for a file the core writes). The owner process MUST NOT use its own privileges on a path the client could not have used:

- Each host declares, per client kind, a **staging root** and a **destination root**. A path outside the declared root is refused `denied`. A host with no sandboxed clients MAY declare the owner's home as both roots. A host whose socket only its own clients can reach, and whose sandboxed client receives files in a directory the owner cannot learn, MAY declare no roots and rely on the rules below: on macOS the App Group container is that boundary (only the app, the extension and unsandboxed processes of the user reach the socket), and the File Provider temporary directory has no location the owner could derive ([file-provider §4.4](../frontends/file-provider.md#44-transfer-paths)).
- The path's parent is resolved without following symbolic links and MUST lie under the root; the final component MUST NOT be a symbolic link.
- `staging` MUST be a regular file owned by the owner uid. It is adopted by rename within the same filesystem; it MAY have other hard links (the system's own name for the file), and the owner then keeps a copy instead, since a writer at the other name would change in place a body the owner maps.
- `dest` MUST NOT exist: the core creates it exclusively, without following links, mode 0600. It never overwrites.

---

## 8. FUSE multi-user access

- By default a mount is reachable only by the mounting user.
- `allowOther` makes the mount reachable by other users. It MUST always be combined with kernel permission checking (`default_permissions`), so access follows the ownership and modes the mount reports, never more.
- Ownership and modes are explicit configuration (`uid`, `gid`, `fileMode`, `dirMode`, [fuse §2.1](../frontends/fuse.md#21-options)), defaulting to the mounting user as owner with modes 0644 (files) and 0755 (directories): read-only for everyone else.
- While the configuration grants write access to the mounting user alone (reported uid is the mounting user's and neither mode has a group or other write bit), the filesystem MUST also refuse every mutating call whose caller uid is not the mounting user's with `EACCES`, independently of the kernel check. A configuration that grants others write access is an explicit decision to let the kernel's check be the only one.
- A read-only domain clears every write bit, whatever the configured modes.
- Request-handler actions reach the mount's owner only over the owner-only socket (§7), never through the mount.

---

## 9. TLS

- A client MUST use TLS to reach a listener or store whose host is not a loopback address, with one exception: an `http-proxy` backend and a setup link MAY name a **local-network host** in cleartext. Any other `http://` URL to a non-loopback host MUST be refused at config validation.
- **Local-network host.** Decided from the URL's text alone, with no name resolved: a name ending in `.local` (mDNS), or an address literal in `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `169.254.0.0/16`, `fc00::/7` or `fe80::/10`. A name is never one by resembling an address: `10.0.0.1.example.org` is a host like any other.
- Cleartext to a local-network host is the operator's statement that the network is trusted. Everything sent is readable by whoever is on it; what the client still requires is that answers are authentic (§4.3). The exception stops at the `http-proxy` backend because its answers can be signed, and a bucket endpoint's cannot.
- The server certificate MUST be verified against a trust store, with hostname verification. There is no option to disable verification.
- **Trust store**: the platform's system store by default (on Windows the user's and the machine's root stores), read at connection setup or reloaded at least at every process start. On Android it is the platform's system CA store only: user-installed CAs MUST NOT be trusted (a user-installed CA is a common interception vector, and apps do not trust them by default); a private CA is trusted only when configured explicitly (`ca_certificate`, below). Cleartext traffic is disallowed except to loopback and to a local-network host.
- **Private CA**: a backend MAY name a PEM bundle (`ca_certificate`). The server certificate MUST then chain to a certificate in that bundle, which replaces the system store for that backend only. Hostname verification still applies.
- A listener serving plaintext MUST bind only loopback addresses unless its `bind` option names another address explicitly (a TLS terminator on another host). The operator accepts that hop.
- A TLS listener loads its certificate and key at start; a missing or unreadable file is fatal to the listener.

### 9.1 TLS implementations

The core's HTTP client ([01 §10](../01-core.md#10-http-request-discipline)) makes every request decision: the requests, pooling, the redial, the stall timeout, retries, pacing, digests and signatures. A **TLS implementation** only carries bytes between that client and a verified peer. It is one of two kinds:

- **over a core connection**: the core resolves the name and connects; the implementation runs the handshake and the session over the socket the core gives it;
- **a platform connection**: the core gives the host, the port and the trust (system store or `ca_certificate` anchors); the platform resolves, connects and handshakes, and answers a byte stream to a verified peer.

Both kinds hand the core the same stream: reads that wait for bytes, writes that wait until the bytes are accepted, and a close; the core can cancel either wait. Whichever the kind:

- It MUST apply this section's trust rules: the system store by default, `ca_certificate` alone when a backend names one (so every implementation accepts custom anchors), hostname verification always, TLS 1.2 at least.
- It carries only TLS. A plain connection is the core's own, and the cleartext rule above (with Android's loopback-only refusal) is checked by the core before any implementation is asked.
- Connection setup is bounded by the core ([01 §10](../01-core.md#10-http-request-discipline)); on expiry the implementation's attempt is cancelled and its socket closed.
- It maps its failures onto two answers: a certificate that does not verify (no trusted chain, a wrong name, an expired certificate) is REFUSED/other, since a retry will not change it; every other failure of resolution, connection, handshake or session is TRANSIENT/link ([failure-model §4.2](failure-model.md#42-http-object-stores)).
- It need only be a client. Listeners use an implementation of the first kind that can serve.

### 9.2 Implementation per host

The default is the host's platform implementation. Its code and trust store are the platform's, shared by every process, so a client parses no CA bundle and keeps no handshake state of its own: on a host that bounds a process's memory well below the core's needs, that is what lets the core fit. Trust then follows the platform's own rules (managed roots, user trust settings, roots fetched on demand, revocation where the platform checks it).

| Host | Platform implementation | Kind |
|---|---|---|
| iOS, macOS | Network.framework | a platform connection |
| Android | none: the implementation's own, with the trust store the host gives ([android §4.1](../frontends/android.md#41-what-the-host-provides)) | over a core connection |
| Windows | SChannel, MAY be absent; then OpenSSL reading the Windows root stores | over a core connection |
| Linux and other Unix | OpenSSL with the system's CA bundle | over a core connection |

The platform's own requirements on a server certificate apply under a private CA too. On Apple hosts a certificate issued after 1 July 2019 must be valid for 825 days at most and name `serverAuth` in its extended key usage, or it is refused however it chains.

A desktop build MAY also carry an implementation that does not depend on the platform (an OpenSSL build, or one in the implementation's own language); the `tls` option ([05 §2](../05-ops-config.md)) selects among those a build has. An iOS build carries only its platform implementation.

---

## 10. Secret handling

### 10.1 Generation and strength

- Setup tools MUST generate http-proxy secrets from the platform CSPRNG: 32 bytes written as 64 lowercase hex characters.
- A configured http-proxy secret shorter than `min_secret_length` (32 characters) MUST be refused by config validation on both client and server. A captured signed request lets an attacker test guesses offline, so a short secret is a weak secret.

### 10.2 At rest

- A file that holds secrets (the config) MUST be created with mode 0600 in a 0700 directory, the mode set on the temporary file at creation, before any byte is written; it is then renamed into place ([durable-queue](durable-queue.md) write rule). Changing the mode after writing leaves a window where it is readable.
- A process loading the config MUST refuse (or, interactively, warn and fix) a config readable by group or other.
- Platform backup and device transfer MUST exclude files holding secrets, the client identity and local domain state (a restored identity or sync state on a second device would push as the first). Android: backup rules excluding them, or backup disabled.

### 10.3 Masking

- Every report that prints configuration (status text and JSON, `tsync config` output, logs) masks secret values as `***`.
- Masking **fails closed**: a field is printed in clear only if its field specification marks it non-secret. A field whose specification is unknown (an unknown driver, a frontend option without a spec, a future field) is masked.
- Signatures, tokens and URLs containing credentials are masked the same way.

### 10.4 In a browser

The status page keeps the secret in page memory only, never in web storage, and signs with the platform's Web Crypto. Outside a secure context (plaintext to a non-loopback origin) it refuses to accept the secret.

### 10.5 Who realises what

These general rules are realised by the hosts, which link here: the vault keystore (§10.6) by every host that has one; staging and destination confinement with exclusive `dest` creation (§7.3) by every host with sandboxed clients; cleartext refusal and trust-store refresh (§9) by every client host, Android included; the platform TLS implementation (§9.2) by every host that has one; backup exclusion (§10.2) by every host with a platform backup; `default_permissions` with read-only `allowOther` (§8) by the FUSE host; socket modes and peer checks (§7) by every IPC server; config written 0600 from creation (§10.2) by every config writer; share token rules and revoke (§6.1) by the share operation.

### 10.6 Vault keys and passphrases

- **The passphrase** is chosen by the user ([vault §2.2](../extensions/vault.md#22-passphrase)). tsync writes it nowhere: not to the config, local state, the store, a keystore or a log, and never shows it back. It is read from a terminal without echo, from standard input, or from an action's request; never from a command-line argument, which other processes can list.
- **The secret key** is generated ([vault §2](../extensions/vault.md#2-keys)) and is what makes a chosen passphrase safe against whoever reads the store. It never reaches the store. It is shown by the command that made it, and again only by the emergency kit, to an enrolled machine given the passphrase ([vault §3.1](../extensions/vault.md#31-emergency-kit)); it lives in each enrolled machine's keystore, or in the owner's memory, under the same rules as K; it is read like the passphrase.
- **K** lives only in the host's keystore or in the owner's memory. It is never written to the config, a local file, the store unwrapped, a log or an IPC reply. Where a host keeps it:
  - macOS: a generic-password item of the login keychain, service `org.feverdreamtv.tsync.vault`, account the domain, created by the daemon, so that its default access list trusts the daemon's code signature alone. No call prompts: the daemon turns keychain interaction off for its process (`SecKeychainSetUserInteractionAllowed`, the switch the login keychain honours) and every query also says `kSecUseAuthenticationUIFail`; a read the keychain would guard with a dialog fails, and K stays in memory. A write updates the item in place, so the earlier entry stands until the new one does; an item another identity of the daemon created refuses the update and is replaced. The data-protection keychain is not used: moving the items there is not specified. The login keychain never syncs; it is in a Time Machine backup encrypted under the user's login password. A build whose signature changes identity (an ad-hoc local build) cannot read an item an earlier build wrote.
  - Android: encrypted with AES-GCM under a non-exportable Android Keystore key; the encrypted K is kept in the app's no-backup storage.
  - iOS: a generic-password item of the data-protection keychain in an access group the app and its
    File Provider extension share ([ios.md §4.1](../frontends/ios.md#41-the-keystore)), service
    `<app id>.vault`, account the entry's name, accessible after the first unlock of the device and
    on this device only (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`), never synchronizable,
    with no access control: no call prompts. Such an item is in no backup another device restores.
    The extension, which owns the domain, writes and deletes both entries; the app reads the secret
    key entry only, to derive an unlock's keys ([vault §6.4](../extensions/vault.md#64-deriving-in-the-caller)).
  - Windows: a generic credential of the user's Credential Manager, target `tsync-vault:<hex16(XXH3(domain name, 0))>:<keyId>` (a domain name may hold `:`; the hash keeps one domain's prefix from matching another's), persisted for the local machine only, never with the enterprise persistence, which roams. No call prompts. A write creates the new entry, then deletes the domain's entries for any other key id, so the earlier entry stands until the new one does.
  - Linux: a Secret Service item in the collection the `default` alias names, with attributes `application = tsync-vault`, `domain` (the entry's name, [vault §6.1](../extensions/vault.md#61-the-keystore)) and `keyId` (the entry's id), label `tsync vault: <name>`, the secret the raw bytes with content type `application/octet-stream`. The owner reaches the provider on its environment's session bus (`DBUS_SESSION_BUS_ADDRESS`, else `$XDG_RUNTIME_DIR/bus`, with an unset `XDG_RUNTIME_DIR` read as `/run/user/<uid>`, where systemd puts the user's bus at login: an owner started by a system unit has neither variable), looked up at each connection and never one started for it, in a `plain` session: the bus is local to the user, whose processes can read the owner's memory anyway. No call prompts: a locked collection or item fails the call, and a call that answers with a prompt fails without the prompt being shown. A write creates the new item with `replace`, then deletes the name's items for any other key id, so the earlier entry stands until the new one does. Each call is bounded by 5 s. `tsync` loads the bus library at run time and declares no dependency on it ([linux-desktop §6.3](../frontends/linux-desktop.md#63-packages)); without it, without a session bus, or with no Secret Service on it, K stays in memory.
  - Any other host: memory. No host falls back to a file.
- **K while an auto-lock policy is in force** lives in the owner's memory only, on every host
  ([vault §6.2](../extensions/vault.md#62-auto-lock)). The screen lock that policy may watch is
  reported to the owner as `vault_lock` with `reason: "screen"`:
  - Linux: by the owner itself, from logind on the system bus: the `Lock` signal of each of the
    user's sessions, the session's `LockedHint` turning `true` (`PropertiesChanged`: a desktop's
    own locker, Plasma's or GNOME's, sets it and sends no `Lock`), and the manager's
    `PrepareForSleep` with `true`.
  - macOS: by the app, on the `com.apple.screenIsLocked` distributed notification and on
    `NSWorkspace.willSleepNotification`.
  - Android: by the app, on `ACTION_SCREEN_OFF`.
  - iOS: by the app, on `protectedDataWillBecomeUnavailableNotification`, only while it runs
    ([ios.md §4.1](../frontends/ios.md#41-the-keystore)).
- K leaves a machine only wrapped in the keyring. A keystore that would copy it to another device or into a backup is not used that way.
- **Plaintext records** exist only in the owner's memory, which keeps those it opened until it forgets their K ([extensions README §4.6](../extensions/README.md#46-opened-records)). Only envelopes reach staged bodies, the chunk cache and the store.
- **Codes and passphrases in a UI.** A client copies a one-time code only on the user's gesture,
  and marks it sensitive where the platform has a marker (macOS `org.nspasteboard.ConcealedType`,
  Android `EXTRA_IS_SENSITIVE`, KDE `x-kde-passwordManagerHint` = `secret`) so clipboard history, sync and previews skip it. It is not cleared
  on a timer: a code expires by itself, and a reader of the clipboard reads it before any timer
  would. A client never copies a passphrase, and keeps a screen that shows a passphrase or codes
  out of screenshots where the platform allows (`FLAG_SECURE`). A client never logs either.
- **Fields for a secret.** Every field a user types or pastes a secret into (a passphrase, a
  secret key, a seed) is masked by default and has a control beside it that shows its value in
  clear while it is on, and masks it again when turned off. The control is per field, starts off
  each time the field is shown, and is never remembered. Turning it on changes nothing else: the
  value is not copied, logged or sent by it, and the screen stays out of screenshots as before.
- Implementations SHOULD overwrite the passphrase, the KEK, K and decrypted records once they are no longer needed, where the runtime allows.
- The replies of `vault_init`, `vault_rekey`, `vault_kit` and `vault_passphrase`, and the `passphrase`, `newPassphrase`, `secretKey` and `keks` members of any vault request, and `vault_derive`'s answer, are never logged; a log of IPC traffic masks them (§10.3).

---

## 11. Request size and time limits (listener)

Every limit below is enforced **before** the resource it guards is spent. Parameters are listener options with the recommended values shown.

| Limit | Value | Enforced | Answer |
|---|---|---|---|
| Request line + headers | 16 KiB; target ≤ 8 KiB | while reading headers | 431 / 414, connection closed |
| Header read time | `header_timeout` 30 s from accept or previous request | reading headers | connection closed |
| Object `PUT` body | `max_put_body` 256 MiB, MUST be ≥ 4 × the largest chunk size a served domain uses and ≥ `MAX_ENTRY_BYTES` ([publication](publication.md) §7). A log entry of one command may be larger than either ([publication](publication.md) §4.5): one above the limit is refused like any body, and the file it carries stays pending and reported | from `Content-Length` before reading; while reading a chunked body | 413 |
| Bulk request body | `max_bulk_body` 1 MiB | same | 413 |
| Bodies of other requests | empty | same | 400 |
| Bytes of bodies in flight | `max_body_memory` 1 GiB, listener-wide, reserved from `Content-Length` before reading | before reading | 503 `busy` |
| Body and response progress | `idle_timeout` 60 s without a byte in either direction | reading, writing | connection closed; slot released |
| Keep-alive idle | `keepalive_timeout` 75 s (clients close idle connections before it) | between requests | connection closed |
| Open connections | `max_connections` 512 | accept | not accepted until one closes |
| Watch hold | 30 s | §4 of the wire | 204 |
| Concurrent share responses | `max_share_responses` 64 | before headers | 503 |
| ZIP member walk | `max_zip_members` 100 000 | while walking, before headers | 413 |
| Whole-file upload | `max_upload_size`, `max_uploads`, `upload_free_floor` ([http-proxy §A4.8](../frontends/http-proxy.md#a48-whole-file-uploads)) | from the signature and `Content-Length`, before reading | 413 / 503 |

Timestamp freshness (§4.2) and route resolution are checked before any body byte is read, so a stale or misrouted request costs no body buffering. Request bodies are then read into memory within the reservation, hashed, and verified before execution.

---

## 12. Status and discovery authorisation

- `/domains`, `/stats` and the status JSON answer a signed request with **only the domains whose secret verifies it**: their sections, their frontend entries, their traffic. The process block lists only those domains in `serves`. Other domains' names, settings and counters are never disclosed.
- A request no route's secret verifies is refused 401.
- Control-socket status requests (§7) are owner-only and see everything.

---

## 13. HTML and browser-facing output

Applies to every page and header a listener or share function serves.

- **JSON inside HTML.** A value embedded in a `<script>` element MUST be serialised with `<`, `>`, `&`, U+2028 and U+2029 escaped as `<`, `>`, `&`, ` `, ` `, or delivered in a non-executable `<script type="application/json">` element read as text.
- **Text and attributes.** Values placed in HTML text or attributes MUST escape `&`, `<`, `>`, `"` and `'`.
- **Single-pass templating.** Placeholders are replaced in one pass over the template; a substituted value is never scanned for placeholders.
- **Served file bytes** (a shared file shown inline or downloaded) MUST carry `Content-Security-Policy: sandbox` and `X-Content-Type-Options: nosniff`, so an HTML or SVG file cannot run script on the listener's origin, where the status page lives.
- **Published sites** (§6.5) are the one exception: their files carry no `Content-Security-Policy`, since they are served on an origin of their own.
- **Headers.** `Content-Disposition` file names use an ASCII fallback with control bytes, bytes above 126, `"` and `\` replaced, plus an RFC 5987 UTF-8 form. No header value is built from unescaped user data.
- Every HTML page carries `X-Content-Type-Options: nosniff` and `Referrer-Policy: no-referrer` (a share URL is a credential and must not leak through `Referer`). The status page also carries `Content-Security-Policy: frame-ancestors 'none'`.

---

## 14. Conformance

An implementation MUST exhibit:

- A signed request whose key contains an empty, `.` or `..` segment, or a leading `/`, is refused before any store is touched; every driver refuses the same keys by itself; a filesystem store follows no symbolic link below its root; a listing containing an invalid name omits it.
- A key outside the route, an unserved domain and a bad signature produce the same status and body.
- A bulk operation with one foreign key is refused whole.
- A configuration with a domain named after a reserved root, or containing `/`, is refused.
- A share manifest naming another domain, a file key outside the domain, or an invalid folder id, is not served. A proxy client cannot read, overwrite, delete or list another domain's share manifests or preview images; share-space listings contain no manifest keys and no preview images.
- A share with a past or missing expiry answers 410; a revoked share answers 404 at once; a share of a folder that was since removed is no longer served.
- A caller-chosen token that is taken is refused, not overwritten.
- A socket in a directory with group or other access is not served; a connection from another uid is closed without an answer.
- A `staging` or `dest` path outside its declared root (where one is declared), or through a symbolic link, is refused `denied`; an existing `dest` is not overwritten.
- With `allowOther`, another user can read and cannot create, write, rename or delete.
- A client refuses a non-loopback `http://` URL; a plaintext listener binds loopback unless told otherwise.
- On Android, a server certificate chaining only to a user-installed CA is refused; one chaining to a configured `ca_certificate` is accepted.
- Over every TLS implementation a build carries: a certificate for another name, an expired one, and one chaining to no trusted root fail REFUSED/other; one chaining to a configured `ca_certificate` is accepted, and the system store is then not consulted for that backend; a peer that accepts the connection and never answers the handshake fails TRANSIENT/link within `CONNECT_TIMEOUT + HANDSHAKE_TIMEOUT`.
- The config is never observable with a mode wider than 0600; unknown fields are masked.
- A request body larger than its limit is refused before it is read; a connection that stops sending is closed after the idle timeout.
- `/stats` signed with one domain's secret mentions no other domain.
- A folder or a shared file named `</script><script>alert(1)</script>` shown on a share page renders as text; a shared HTML file served inline runs no script on the listener origin.
- After a vault is initialised and used, no store object, local file, config or log holds the passphrase, K, a seed, a password or a plaintext label; on Linux without a Secret Service, restarting the owner leaves the vault locked; `tsync vault unlock` takes no passphrase argument.
