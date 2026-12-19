"""Pending shares through the share function (http-proxy §A9.10), against moto:

    pytest lambda/test_pending.py
"""

import json

import pytest

import test_site as site_tests
from test_handler import (
    BROWSER,
    BUCKET,
    DOMAIN,
    _slug,
    event,
    load_handler,
    ns,
    put_anchor,
    put_file,
    s3,  # noqa: F401
    share_manifest,
)

FILE, DIR = "b1", "b2"


def file_share(s3, pending=True, name="notes.txt"):
    share_manifest(s3, FILE, {
        "v": 1, "expires": 9_999_999_999, "domain": DOMAIN, "type": "file",
        "key": ns("alb") + _slug(name), "filename": name, "pending": pending,
    })


def dir_share(s3, pending=True, **more):
    share_manifest(s3, DIR, {
        "v": 1, "expires": 9_999_999_999, "domain": DOMAIN, "type": "dir",
        "folderId": "alb", "filename": "alb.zip", "pending": pending, **more,
    })


def held_back(resp):
    return (
        resp["statusCode"] == 503
        and resp["headers"]["Retry-After"] == "30"
        and resp["headers"]["Cache-Control"] == "no-store"
        and resp["body"] == "still being uploaded\n"
    )


def get(h, token, sub="", **kw):
    return h.handler(event(token, sub, **kw), None)


def state(h, token):
    resp = get(h, token, "state")
    assert resp["statusCode"] == 200
    assert resp["headers"]["Cache-Control"] == "no-store"
    return json.loads(resp["body"])


@pytest.mark.parametrize("older_version", [False, True])
def test_file(s3, older_version):
    h = load_handler()
    if older_version:
        put_file(s3, "alb", "notes.txt", [("aaaa-0001", b"old")])
    file_share(s3)
    page = get(h, FILE, accept=BROWSER)
    assert page["statusCode"] == 200
    assert page["headers"]["Cache-Control"] == "no-store"
    assert '"pending": true' in page["body"] and '"waiting": true' in page["body"]
    for sub in ("", "download", "f"):
        assert held_back(get(h, FILE, sub)), sub
    assert get(h, FILE, "preview")["statusCode"] == 200
    assert state(h, FILE) == {"pending": True}
    put_file(s3, "alb", "notes.txt", [("aaaa-0002", b"new")])
    file_share(s3, pending=False)
    assert get(h, FILE, "download")["statusCode"] == 302
    assert state(h, FILE) == {"pending": False}


def test_folder(s3):
    h = load_handler()
    dir_share(s3)
    # Nothing of it arrived: not taken for a removed folder.
    assert get(h, DIR, accept=BROWSER)["statusCode"] == 200
    assert held_back(get(h, DIR, "list"))
    assert get(h, DIR, "preview")["statusCode"] == 200
    put_anchor(s3, "alb", ".tsync-root", "alb")
    put_file(s3, "alb", "here.txt", [("aaaa-0003", b"here")])
    page = get(h, DIR, accept=BROWSER)
    assert '"pending": true' in page["body"] and '"waiting"' not in page["body"]
    assert [f["name"] for f in json.loads(get(h, DIR, "list")["body"])["files"]] == ["here.txt"]
    assert get(h, DIR, "f", query={"path": "here.txt"})["statusCode"] == 302
    assert held_back(get(h, DIR, "f", query={"path": "later.txt"}))
    for sub in ("download", "prepare", "progress"):
        assert held_back(get(h, DIR, sub)), sub
    # No archive was begun, which would be reused once the share is ready.
    assert s3.list_objects_v2(Bucket=BUCKET, Prefix="tsync/shares/cache/")["KeyCount"] == 0
    dir_share(s3, pending=False)
    assert get(h, DIR, "f", query={"path": "later.txt"})["statusCode"] == 404
    assert get(h, DIR, "prepare")["statusCode"] == 200


def test_a_site(s3, monkeypatch):
    monkeypatch.setenv("SITES_BUCKET", "")
    monkeypatch.setenv("SITES_DOMAIN", "")
    h = site_tests.load_handler()
    put_anchor(s3, "alb", ".tsync-root", "alb")
    dir_share(s3, site=True)
    # The sites bucket does not exist here: publishing would fail.
    page = get(h, DIR, accept=BROWSER)
    assert page["statusCode"] == 200 and '"waiting": true' in page["body"]
    assert held_back(get(h, DIR))
    assert held_back(get(h, DIR, "list"))


def test_a_site_on_its_own_domain(s3):
    h = site_tests.load_handler()
    s3.create_bucket(Bucket=site_tests.SITES)
    token = site_tests.TOKEN
    site_tests.site_folder(s3)
    manifest = {
        "v": 1, "expires": 9_999_999_999, "domain": "d", "type": "dir",
        "folderId": "site", "filename": "site.zip", "site": True,
    }
    page = site_tests.on(site_tests.SITES_DOMAIN, "/%s/" % token)
    share_manifest(s3, token, {**manifest, "pending": True})
    assert held_back(h.handler(page, None))
    assert site_tests.published(s3) == []
    share_manifest(s3, token, manifest)
    assert h.handler(page, None)["statusCode"] == 200
    assert "index.html" in site_tests.published(s3)


def test_a_revoked_link_is_gone(s3):
    h = load_handler()
    assert get(h, FILE)["statusCode"] == 404
