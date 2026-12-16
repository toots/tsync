"""Folder archives built through the GCS store (object-store-common §6.1),
against fake-gcs-server, started as for test_store_gcs.py:

    STORAGE_EMULATOR_HOST=http://localhost:4443 pytest lambda/test_archive_gcs.py

Compose has no smallest part, so 1 MiB parts cut this folder into more than
COMPOSE_MAX, and the join tiers through temporary objects.
"""

import importlib
import io
import json
import os
import sys
import zipfile

import pytest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

os.environ.setdefault("STORAGE_EMULATOR_HOST", "http://localhost:4443")
os.environ.update(BUCKET="tsync-test", SHARES_PREFIX="p/shares/", STORE="gcs")

from google.cloud import storage  # noqa: E402

import manifest  # noqa: E402

MIB = 1 << 20
CHUNK = 4 * MIB
CACHE = "p/shares/cache/d/"


class Clock:
    def __init__(self, calls=10_000):
        self.calls = calls

    def get_remaining_time_in_millis(self):
        self.calls -= 1
        return 900_000 if self.calls >= 0 else 0


@pytest.fixture
def h(monkeypatch):
    admin = storage.Client(project="test")
    try:
        admin.create_bucket(os.environ["BUCKET"])
    except Exception:
        pass
    for blob in admin.list_blobs(os.environ["BUCKET"]):
        blob.delete()
    import handler

    h = importlib.reload(handler)
    monkeypatch.setattr(h.archive, "PART_MIN", MIB)
    return h


def put_file(h, folder, name, body):
    keys = []
    for i in range(0, max(len(body), 1), CHUNK):
        key = ("%016x" % (len(keys) + 1)) + "-" + name.encode().hex()[:16].ljust(16, "0")
        h.store.put_bytes(h.chunk_key("p/d/chunks/", key), body[i:i + CHUNK])
        keys.append(key)
    h.store.put_bytes("p/d/manifests/%s/%s" % (folder, name.encode().hex()), manifest.encode(
        name=name, size=len(body), chunk_size=CHUNK, mtime=1_700_000_000 * 10**9,
        created=1_700_000_000 * 10**9, h1="1" * 16, h2="2" * 16, symlink=None, keys=keys,
    ))


def share(h, token):
    h.store.put_bytes("p/d/manifests/f/.tsync-parent",
                      json.dumps({"parent": ".tsync-root", "name": "f"}).encode())
    h.store.put_bytes("p/shares/" + token, json.dumps({
        "v": 1, "domain": "d", "type": "dir", "folderId": "f",
        "filename": "f.zip", "expires": 9_999_999_999,
    }).encode())
    return token


def ask(h, token, clock):
    return json.loads(h.handler({"rawPath": "/%s/prepare" % token}, clock)["body"])


def test_a_build_over_many_calls_equals_one_built_in_one(h):
    big = os.urandom(40 * MIB + 7)
    put_file(h, "f", "a.bin", big)
    put_file(h, "f", "b.txt", b"hello\n")
    assert ask(h, share(h, "aa01"), Clock()) == {"state": "ready"}
    token, calls = share(h, "aa02"), 0
    while ask(h, token, Clock(5))["state"] != "ready":
        calls += 1
        assert calls < 20
    assert calls > 1
    whole = h.store.get_bytes(CACHE + "aa01.data")
    assert h.store.get_bytes(CACHE + "aa02.data") == whole
    zf = zipfile.ZipFile(io.BytesIO(whole))
    assert zf.namelist() == ["f/", "f/a.bin", "f/b.txt"]
    assert zf.read("f/a.bin") == big
    assert sorted(h.store.list_keys(CACHE)) == [CACHE + "aa01.data", CACHE + "aa02.data"]
