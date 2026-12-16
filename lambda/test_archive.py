"""Folder archives built in the bucket ahead of their download
(object-store-common §6.1), against moto:

    pytest lambda/test_archive.py

Parts are 5 MiB here, S3's smallest, so the folder below cuts into three and
every boundary splits a file's data.
"""

import io
import json
import os
import time
import zipfile

import pytest

from test_handler import (
    BUCKET,
    PREFIX,
    _chunk_key,
    dir_share,
    event,
    follow,
    load_handler,
    put,
    put_file,
    put_folder,
    s3,  # noqa: F401
)

MIB = 1 << 20
CACHE = PREFIX + "cache/d/"
BIG = (os.urandom(8 * MIB), os.urandom(MIB + MIB // 2))
MID = os.urandom(2 * MIB + 3)


class Clock:
    """An invocation context whose call has time for [calls] more checks."""

    def __init__(self, calls=10_000, on_check=None):
        self.calls = calls
        self.on_check = on_check

    def get_remaining_time_in_millis(self):
        if self.on_check:
            self.on_check()
        self.calls -= 1
        return 900_000 if self.calls >= 0 else 0


@pytest.fixture
def h(monkeypatch):
    h = load_handler()
    monkeypatch.setattr(h.archive, "PART_MIN", 5 * MIB)
    return h


def folder(s3, token="aa01"):
    put_file(s3, "f", "a.txt", [("a001-0001", b"hello\n")])
    put_file(s3, "f", "big.bin", [("b001-0001", BIG[0]), ("b001-0002", BIG[1])])
    put_folder(s3, "f", "empty", "fe")
    put_folder(s3, "f", "sub", "fs")
    put_file(s3, "fs", "mid.bin", [("c001-0001", MID)])
    return dir_share(s3, token, "f", "f.zip")


def ask(h, token, sub, clock=None):
    resp = h.handler(event(token, sub), clock or Clock())
    return json.loads(resp["body"]) if sub in ("prepare", "progress") else resp


def keys(s3, prefix=CACHE):
    out = s3.list_objects_v2(Bucket=BUCKET, Prefix=prefix).get("Contents", [])
    return sorted(o["Key"][len(prefix):] for o in out)


def record(s3, token):
    return json.loads(
        s3.get_object(Bucket=BUCKET, Key=CACHE + token + ".build")["Body"].read()
    )


def build_one_part_per_call(h, token):
    calls = 0
    while ask(h, token, "prepare", Clock(1))["state"] != "ready":
        calls += 1
        assert calls < 20
    return calls


def test_one_call_builds_the_archive_and_leaves_no_build_object(s3, h):
    token = folder(s3)
    assert ask(h, token, "progress") == {"state": "idle"}
    body, key = follow(s3, h.handler(event(token, "download"), Clock()))
    assert key == CACHE + token + ".data"
    zf = zipfile.ZipFile(io.BytesIO(body))
    assert zf.namelist() == ["f/", "f/a.txt", "f/big.bin", "f/empty/", "f/sub/", "f/sub/mid.bin"]
    assert zf.testzip() is None
    assert zf.read("f/big.bin") == BIG[0] + BIG[1]
    assert zf.read("f/sub/mid.bin") == MID
    assert keys(s3) == [token + ".data"]
    assert ask(h, token, "progress") == {"state": "ready"}


def test_a_build_over_many_calls_equals_one_built_in_one(s3, h):
    one = folder(s3, "aa01")
    many = dir_share(s3, "aa02", "f", "f.zip")
    whole, _ = follow(s3, h.handler(event(one, "download"), Clock()))
    # Three parts, one per call, and a last call to join them.
    assert build_one_part_per_call(h, many) == 3
    assert follow(s3, h.handler(event(many, "download"), Clock()))[0] == whole


def test_a_stopped_build_reports_its_progress_and_is_free_to_resume(s3, h):
    token = folder(s3)
    state = ask(h, token, "prepare", Clock(1))
    total = record(s3, token)["total"]
    assert state == {"state": "idle", "done": 5 * MIB, "total": total}
    names = keys(s3)
    build_id = record(s3, token)["id"]
    assert names == [token + ".build", "%s.build.%s.0" % (token, build_id),
                     "%s.build.%s.members" % (token, build_id)]
    assert ask(h, token, "prepare", Clock(1))["done"] == 10 * MIB


def test_a_part_written_twice_is_the_same_bytes(s3, h):
    token = folder(s3)
    ask(h, token, "prepare", Clock(2))
    r = record(s3, token)
    parts = [CACHE + "%s.build.%s.%d" % (token, r["id"], n) for n in (0, 1)]
    first = [s3.get_object(Bucket=BUCKET, Key=k)["Body"].read() for k in parts]
    r.update(next=0, crcs=[], crc="00000000", at=0)
    put(s3, CACHE + token + ".build", json.dumps(r).encode())
    ask(h, token, "prepare", Clock(2))
    assert [s3.get_object(Bucket=BUCKET, Key=k)["Body"].read() for k in parts] == first


def test_a_build_checkpointed_by_another_request_is_left_alone(s3, h):
    token = folder(s3)
    put(s3, CACHE + token + ".build",
        json.dumps({"v": 1, "id": "1" * 32, "phase": "listing", "at": int(time.time())}).encode())
    assert ask(h, token, "prepare") == {"state": "building"}
    resp = h.handler(event(token, "download"), Clock())
    assert resp["statusCode"] == 503
    assert resp["headers"]["Retry-After"] == "10"
    assert keys(s3) == [token + ".build"]


def test_a_download_out_of_time_is_503_then_302(s3, h):
    token = folder(s3)
    resp = h.handler(event(token, "download"), Clock(1))
    assert resp["statusCode"] == 503
    assert resp["headers"]["Retry-After"] == "10"
    while h.handler(event(token, "download"), Clock(1))["statusCode"] == 503:
        pass
    assert follow(s3, h.handler(event(token, "download"), Clock()))[0][:4] == b"PK\x03\x04"


def test_a_missing_chunk_fails_the_build(s3, h):
    token = folder(s3)
    s3.delete_object(Bucket=BUCKET, Key=_chunk_key("c001-0001"))
    failed = {"state": "failed", "error": "a file of this folder could not be read"}
    assert ask(h, token, "prepare") == failed
    assert ask(h, token, "progress") == failed
    assert keys(s3) == [token + ".build"]
    # Asked again, a new build meets the same chunk.
    first = record(s3, token)["id"]
    assert ask(h, token, "prepare") == failed
    assert record(s3, token)["id"] != first


def test_too_many_members_fails_the_build(s3, h, monkeypatch):
    monkeypatch.setattr(h.archive, "MAX_MEMBERS", 3)
    token = folder(s3)
    assert ask(h, token, "prepare") == {
        "state": "failed", "error": "too many files to put in one archive"}


def test_a_revoked_share_stops_its_build(s3, h, monkeypatch):
    monkeypatch.setattr(h.archive, "CHECKPOINT", 0)
    token = folder(s3)
    ask(h, token, "prepare", Clock(1))
    revoke = lambda: s3.delete_object(Bucket=BUCKET, Key=PREFIX + token)  # noqa: E731
    h.handler(event(token, "prepare"), Clock(on_check=revoke))
    assert token + ".data" not in keys(s3)
    assert record(s3, token)["next"] == 1


def test_a_replaced_record_stops_the_older_build(s3, h, monkeypatch):
    monkeypatch.setattr(h.archive, "CHECKPOINT", 0)
    token = folder(s3)
    ask(h, token, "prepare", Clock(1))
    r = record(s3, token)
    other = dict(r, id="2" * 32, at=int(time.time()))

    def replace():
        put(s3, CACHE + token + ".build", json.dumps(other).encode())

    h.handler(event(token, "prepare"), Clock(on_check=replace))
    assert token + ".data" not in keys(s3)
    assert record(s3, token)["id"] == "2" * 32
