"""A folder share serves only filed folders (data-model/backend §6.2) and never
the reserved root name (spec 01 §2.3), on every route that walks the folder:

    pytest lambda/test_filed_folders.py
"""

import io
import json
import zipfile

from test_handler import (
    BUCKET,
    DOMAIN_PREFIX,
    PREFIX,
    dir_share,
    event,
    follow,
    load_handler,
    put_anchor,
    put_file,
    put_folder,
    s3,  # noqa: F401
)


def listing(h, token, path=""):
    resp = h.handler(event(token, "list", {"path": path}), None)
    return resp["statusCode"], json.loads(resp["body"]) if resp["statusCode"] == 200 else None


def zip_names(s3, h, token):
    body, _ = follow(s3, h.handler(event(token, "download"), None))
    return zipfile.ZipFile(io.BytesIO(body)).namelist()


def test_a_removed_shared_folder_is_not_served(s3):
    h = load_handler()
    put_file(s3, "f", "a.txt", [("a001-0001", b"a")])
    token = dir_share(s3, "aa01", "f", "f.zip")
    assert listing(h, token)[0] == 200
    s3.delete_object(Bucket=BUCKET, Key=DOMAIN_PREFIX + "f/.tsync-parent")
    for sub, query in [("", None), ("list", None), ("f", {"path": "a.txt"}),
                       ("download", None), ("prepare", None), ("progress", None)]:
        assert h.handler(event(token, sub, query), None)["statusCode"] == 404, sub


def test_a_disowned_marker_is_absent(s3):
    h = load_handler()
    put_folder(s3, "f", "old", "m")
    put_folder(s3, "f", "new", "m")
    put_file(s3, "m", "x.txt", [("a001-0001", b"x")])
    token = dir_share(s3, "aa01", "f", "f.zip")
    assert listing(h, token)[1]["dirs"] == ["new"]
    assert listing(h, token, "old")[0] == 404
    assert h.handler(event(token, "f", {"path": "old/x.txt"}), None)["statusCode"] == 404
    assert h.handler(event(token, "f", {"path": "new/x.txt"}), None)["statusCode"] == 302
    assert zip_names(s3, h, token) == ["f/", "f/new/", "f/new/x.txt"]


def test_an_unanchored_subfolder_is_absent(s3):
    h = load_handler()
    put_folder(s3, "f", "gone", "g")
    s3.delete_object(Bucket=BUCKET, Key=DOMAIN_PREFIX + "g/.tsync-parent")
    token = dir_share(s3, "aa01", "f", "f.zip")
    assert listing(h, token)[1]["dirs"] == []


def test_a_root_share_omits_the_reserved_root_name(s3):
    h = load_handler()
    put_file(s3, ".tsync-root", "a.txt", [("a001-0001", b"a")])
    put_folder(s3, ".tsync-root", ".tsync-ext", "ext")
    put_file(s3, "ext", "secret", [("a002-0001", b"s")])
    put_folder(s3, ".tsync-root", "sub", "s")
    put_folder(s3, "s", ".tsync-ext", "deep")
    token = dir_share(s3, "aa01", ".tsync-root", "all.zip")
    assert listing(h, token)[1] == {"dirs": ["sub"], "files": [{"name": "a.txt", "size": 1}]}
    assert listing(h, token, ".tsync-ext")[0] == 404
    assert h.handler(event(token, "f", {"path": ".tsync-ext/secret"}), None)["statusCode"] == 404
    assert listing(h, token, "sub")[1]["dirs"] == [".tsync-ext"]
    assert zip_names(s3, h, token) == ["all/", "all/a.txt", "all/sub/", "all/sub/.tsync-ext/"]
    assert [rel for rel, _ in h.site_files({"domain": "d", "folderId": ".tsync-root"})] == ["a.txt"]


def test_a_build_whose_folder_is_removed_stops_and_leaves_nothing(s3, monkeypatch):
    h = load_handler()
    monkeypatch.setattr(h.archive, "CHECKPOINT", 0)
    put_file(s3, "f", "a.txt", [("a001-0001", b"a")])
    token = dir_share(s3, "aa01", "f", "f.zip")
    put_anchor(s3, "f", ".tsync-root", "f")

    class Clock:
        def get_remaining_time_in_millis(self):
            s3.delete_object(Bucket=BUCKET, Key=DOMAIN_PREFIX + "f/.tsync-parent")
            return 900_000

    h.handler(event(token, "prepare"), Clock())
    left = s3.list_objects_v2(Bucket=BUCKET, Prefix=PREFIX + "cache/").get("Contents", [])
    assert left == []


def test_an_unreadable_anchor_while_a_build_stops_answers_its_progress(s3, monkeypatch):
    h = load_handler()
    monkeypatch.setattr(h.archive, "CHECKPOINT", 0)
    put_file(s3, "f", "a.txt", [("a001-0001", b"a")])
    token = dir_share(s3, "aa01", "f", "f.zip")
    record = PREFIX + "cache/d/" + token + ".build"
    anchor = h.anchor

    class Clock:
        def get_remaining_time_in_millis(self):
            s3.put_object(Bucket=BUCKET, Key=record, Body=json.dumps(
                {"v": 1, "id": "2" * 32, "phase": "listing", "at": 9_999_999_999}).encode())

            def unreachable(ns):
                raise ConnectionError()

            monkeypatch.setattr(h, "anchor", unreachable)
            return 900_000

    resp = h.handler(event(token, "prepare"), Clock())
    monkeypatch.setattr(h, "anchor", anchor)
    assert resp["statusCode"] == 200
    assert json.loads(resp["body"])["state"] == "building"
