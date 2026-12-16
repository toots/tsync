"""Folder archives built in the bucket ahead of their download
(object-store-common §6.1).

handler.py makes one [Build] per request for a folder share and calls
[progress] (the `progress` route) or [take] (`prepare` and `download`). [take]
works on the build when no other request has checkpointed it within STALE: it
lists the members, writes the archive's parts as build objects in order,
checkpoints, and, once every part is written, has the bucket join them into the
archive. A call that runs short of time stops at a part boundary, and the next
request resumes from the record.
"""

import concurrent.futures
import json
import secrets
import threading
import time
import traceback
import zlib

import zip64

PART_MIN = 16 << 20
PART_MAX = 512 << 20
PART_COUNT_MAX = 10_000
MAX_MEMBERS = 100_000
CHECKPOINT = 10
STALE = 60
MARGIN = 60
RETRY_AFTER = 10
UPLOADS_IN_FLIGHT = 4
PART_BUDGET = 1 << 30
READ_AHEAD = 8
JOIN_PER_PART = 0.02
ATTEMPTS = 3

MISSING = "a file of this folder could not be read"
TOO_MANY = "too many files to put in one archive"
TOO_LARGE = "this folder is too large to put in one archive"
BROKEN = "this folder's archive could not be made"


class Failed(Exception):
    """A failure another build would meet again; its argument is the sentence
    for the visitor."""


class Stopped(Exception):
    """Another build replaced this one, or the share is gone."""


def part_size(total):
    mib = 1 << 20
    size = -(-max(PART_MIN, -(-total // PART_COUNT_MAX)) // mib) * mib
    if size > PART_MAX:
        raise Failed(TOO_LARGE)
    return size


def uploads_in_flight(size):
    """A worker holds this many parts in flight, the one it fills and a copy of
    that one: at most PART_BUDGET of them in flight, and always one."""
    return max(1, min(UPLOADS_IN_FLIGHT, PART_BUDGET // size))


def to_members(listing):
    return [
        zip64.Member(e["name"], dir="keys" not in e, size=e.get("size", 0),
                     mtime=e.get("mtime", 0) / 1e9)
        for e in listing
    ]


class Cursor:
    """The archive's bytes from a part boundary on, carrying the CRCs: [crcs]
    of every member whose data ends at or before [pos], [crc] the running one of
    the member whose data [pos] splits."""

    def __init__(self, layout, listing, read_chunk, pos, crcs, crc):
        self.layout = layout
        self.listing = listing
        self.read_chunk = read_chunk
        self.pos = pos
        self.crcs = list(crcs)
        self.crc = crc

    def read(self, n):
        out = bytearray()
        end = self.pos + n
        while self.pos < end:
            out += self._step(end)
        return bytes(out)

    def _step(self, end):
        """The bytes from [pos] to the end of its segment or [end]."""
        lay, i = self.layout, len(self.crcs)
        if i == len(lay.members):
            tail = lay.tail(self.crcs)
            piece = tail[self.pos - lay.central:end - lay.central]
        elif self.pos < lay.data[i]:
            m = lay.members[i]
            header = zip64.local_header(m.name, m.mtime)
            piece = header[self.pos - lay.header[i]:end - lay.header[i]]
        else:
            m, start = lay.members[i], lay.data[i]
            off = self.pos - start
            if off < m.size:
                piece = self._data(i, off, min(end - self.pos, m.size - off))
                self.crc = zlib.crc32(piece, self.crc)
            else:
                d = zip64.descriptor(self.crc, m.size)
                piece = d[off - m.size:off - m.size + end - self.pos]
                if off - m.size + len(piece) == zip64.DESCRIPTOR:
                    self.crcs.append(self.crc)
                    self.crc = 0
        self.pos += len(piece)
        return piece

    def _data(self, i, off, n):
        e = self.listing[i]
        cs = e["chunk"]
        k = off // cs
        body = self.read_chunk(i, k)
        want = min(cs, e["size"] - k * cs)
        if len(body) != want:
            raise Failed(MISSING)
        return body[off - k * cs:off - k * cs + min(n, want - (off - k * cs))]


class Reader:
    """Chunk bodies by (member, chunk index), fetched READ_AHEAD ahead in
    archive order."""

    def __init__(self, listing, get, pool):
        self.order = [
            (i, k) for i, e in enumerate(listing) for k in range(len(e.get("keys", [])))
        ]
        self.index = {ref: n for n, ref in enumerate(self.order)}
        self.listing = listing
        self.get = get
        self.pool = pool
        self.pending = {}
        self.last = (None, None)

    def _fetch(self, ref):
        i, k = ref
        try:
            return self.get(self.listing[i]["keys"][k])
        except FileNotFoundError:
            raise Failed(MISSING)

    def __call__(self, i, k):
        if self.last[0] == (i, k):
            return self.last[1]
        n = self.index[(i, k)]
        for ref in self.order[n:n + READ_AHEAD]:
            if ref not in self.pending:
                self.pending[ref] = self.pool.submit(self._fetch, ref)
        for ref in [r for r in self.pending if self.index[r] < n]:
            del self.pending[ref]
        self.last = ((i, k), self.pending.pop((i, k)).result())
        return self.last[1]


class Build:
    def __init__(self, store, cache, token, list_members, chunk_key, alive, time_left):
        """[list_members(tick)] walks the folder into a member list, calling
        [tick] as it goes; [chunk_key] names a chunk's object; [alive] says the
        share is still served; [time_left] is this call's remaining seconds."""
        self.store = store
        self.token = token
        self.archive = cache + token + ".data"
        self.record_key = cache + token + ".build"
        self.objects = cache + token + ".build."
        self.list_members = list_members
        self.chunk_key = chunk_key
        self.alive = alive
        self.time_left = time_left
        self.build_id = None

    def _object(self, build_id, name):
        return "%s%s.%s" % (self.objects, build_id, name)

    def _record(self):
        try:
            return json.loads(self.store.get_bytes(self.record_key))
        except (FileNotFoundError, ValueError):
            return None

    def _write(self, record, released=False):
        """[released]: written as already stale, so the next request resumes at
        once."""
        record["at"] = int(time.time()) - (STALE if released else 0)
        self.store.put_bytes(self.record_key, json.dumps(record).encode())
        return record

    def _fresh(self, record):
        return record is not None and time.time() - record.get("at", 0) < STALE

    def progress(self, record=None):
        if self.store.exists(self.archive):
            return {"state": "ready"}
        record = record or self._record()
        if record is None:
            return {"state": "idle"}
        if record.get("phase") == "failed":
            return {"state": "failed", "error": record.get("error", MISSING)}
        out = {"state": "building" if self._fresh(record) else "idle"}
        if record.get("phase") == "parts":
            out["total"] = record["total"]
            out["done"] = min(record["next"] * record["part"], record["total"])
        return out

    def take(self):
        """Works on the build when this request may, then answers the progress."""
        if self.store.exists(self.archive):
            return {"state": "ready"}
        record = self._record()
        if self._fresh(record) and record.get("phase") != "failed":
            return self.progress(record)
        try:
            if record is None or record.get("phase") in ("failed", "listing"):
                errors = record.get("errors", 0) if record and record["phase"] == "listing" else 0
                record = self._start(errors)
            self._resume(record)
        except Failed as e:
            self._fail(str(e))
        except Stopped:
            if self.build_id and not self.alive():
                self._delete_objects()
                self.store.delete(self.record_key)
        except Exception:
            traceback.print_exc()
            self._count_error()
        return self.progress()

    def _count_error(self):
        """An error another attempt may not meet: the build is released for the
        next request, and fails after ATTEMPTS in a row without a checkpoint
        that advanced it."""
        current = self._record()
        if current is None or current.get("id") != self.build_id:
            return
        current["errors"] = current.get("errors", 0) + 1
        if current["errors"] >= ATTEMPTS:
            self._fail(BROKEN)
        else:
            self._write(current, released=True)

    def _start(self, errors=0):
        self.build_id = secrets.token_hex(16)
        record = self._write({"v": 1, "id": self.build_id, "phase": "listing",
                              "errors": errors})
        last = [time.monotonic()]

        def tick():
            if time.monotonic() - last[0] >= CHECKPOINT:
                if self.time_left() < MARGIN:
                    raise Failed(TOO_MANY)
                self._checkpoint(record)
                last[0] = time.monotonic()

        listing = self.list_members(tick)
        if len(listing) > MAX_MEMBERS:
            raise Failed(TOO_MANY)
        self.store.put_bytes(
            self._object(record["id"], "members"), json.dumps(listing).encode()
        )
        total = zip64.Layout(to_members(listing)).total
        record.update(phase="parts", total=total, part=part_size(total), next=0,
                      crcs=[], crc="00000000", errors=0)
        return self._checkpoint(record)

    def _checkpoint(self, record, released=False):
        current = self._record()
        if current is None or current.get("id") != record["id"] or not self.alive():
            raise Stopped()
        return self._write(record, released)

    def _resume(self, record):
        self.build_id = record["id"]
        try:
            listing = json.loads(self.store.get_bytes(self._object(record["id"], "members")))
        except FileNotFoundError:
            listing = None
        if listing is None:
            return self._resume(self._start())
        layout = zip64.Layout(to_members(listing))
        size, count = record["part"], -(-layout.total // record["part"])
        in_flight = uploads_in_flight(size)
        with concurrent.futures.ThreadPoolExecutor(READ_AHEAD) as reads, \
                concurrent.futures.ThreadPoolExecutor(UPLOADS_IN_FLIGHT) as uploads:
            cursor = Cursor(
                layout, listing,
                Reader(listing, lambda k: self.store.get_bytes(self.chunk_key(k)), reads),
                record["next"] * size, [int(c, 16) for c in record["crcs"]],
                int(record["crc"], 16),
            )
            n, inflight, last = record["next"], [], time.monotonic()
            first = n

            def checkpoint(released=False):
                for f in inflight:
                    f.result()
                inflight.clear()
                record.update(next=n, crcs=["%08x" % c for c in cursor.crcs],
                              crc="%08x" % cursor.crc)
                if n > first:
                    record["errors"] = 0
                self._checkpoint(record, released)

            while n < count and self.time_left() >= MARGIN:
                part = cursor.read(min(size, layout.total - n * size))
                inflight.append(uploads.submit(
                    self.store.put_bytes, self._object(record["id"], n), part))
                n += 1
                if len(inflight) >= in_flight:
                    inflight.pop(0).result()
                if time.monotonic() - last >= CHECKPOINT:
                    checkpoint()
                    last = time.monotonic()
            done = n == count and self.time_left() >= MARGIN + JOIN_PER_PART * count
            checkpoint(released=not done)
        if done:
            self._finish(record, count)

    def _finish(self, record, count):
        """Joins the parts while a thread keeps the record fresh, so no other
        request starts a join of its own."""
        parts = [self._object(record["id"], n) for n in range(count)]
        joined = threading.Event()

        def keep_fresh():
            while not joined.wait(CHECKPOINT):
                try:
                    self._checkpoint(record)
                except Stopped:
                    return

        fresh = threading.Thread(target=keep_fresh, daemon=True)
        fresh.start()
        try:
            self.store.assemble(parts, self.archive)
        finally:
            joined.set()
            fresh.join()
        self.store.delete_many(parts + [self._object(record["id"], "members")])
        self.store.delete(self.record_key)

    def _delete_objects(self):
        self.store.delete_many(list(self.store.list_keys(self._object(self.build_id, ""))))

    def _fail(self, sentence):
        """Marks the record failed only while it still names this build."""
        current = self._record()
        if current is not None and current.get("id") == self.build_id:
            self._write({"v": 1, "id": self.build_id, "phase": "failed", "error": sentence})
        self._delete_objects()
