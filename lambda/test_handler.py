"""Moto-backed tests for the share Lambda. Run manually:

    python3 -m venv .venv && . .venv/bin/activate
    pip install boto3 moto pytest
    pytest lambda/test_handler.py

The Lambda navigates the inode layout by id — it lists a folder namespace
(manifests/<id>/…) and reads each child's body for its name/id/size — so these
fixtures don't need any hashing: a child's key can be any unique suffix under its
folder's namespace (here, a slug of its name).
"""

import base64
import hashlib
import importlib
import io
import json
import os
import urllib.parse
import zipfile

import boto3
import pytest
from moto import mock_aws

import manifest

BUCKET = "tsync-test"
PREFIX = "p/shares/"  # == SHARES_PREFIX; share manifest key is PREFIX + token
# A share names its domain; the handler finds the domain's tree beside the shares.
DOMAIN = "d"
CHUNK_PREFIX = "p/d/chunks/"
DOMAIN_PREFIX = "p/d/manifests/"  # a folder's namespace is DOMAIN_PREFIX + <id> + "/"


def load_handler(max_bytes=10 * 1024**3):
    os.environ.update(
        BUCKET=BUCKET, SHARES_PREFIX=PREFIX, PRESIGN_TTL="600",
        MAX_BYTES=str(max_bytes),
    )
    import handler

    return importlib.reload(handler)


BROWSER = "text/html,application/xhtml+xml,*/*;q=0.8"


def event(token, sub="", query=None, accept=None, headers=None):
    path = "/" + token + (("/" + sub) if sub else "")
    headers = dict(headers or {})
    if accept:
        headers["accept"] = accept
    return {"rawPath": path, "queryStringParameters": query or {}, "headers": headers}


def jpeg(w, h, marker=0xC0, precision=8, pad=0):
    """A frame header alone: SOI, APP0 segments holding `pad` bytes, a frame of
    `marker`, EOI."""
    out = b"\xff\xd8"
    while pad > 0:
        n = min(pad, 60_000)
        out += b"\xff\xe0" + (2 + n).to_bytes(2, "big") + b"x" * n
        pad -= n
    out += bytes([0xFF, 0xFF, marker]) + (11).to_bytes(2, "big") + bytes([precision])
    out += h.to_bytes(2, "big") + w.to_bytes(2, "big") + bytes([1, 1, 0x11, 0])
    return out + b"\xff\xd9"


def put(s3, key, body):
    s3.put_object(Bucket=BUCKET, Key=key, Body=body)


def _slug(name):
    # A unique, key-safe child suffix; the value is opaque to the Lambda.
    return hashlib.sha1(name.encode()).hexdigest()[:16]


CHUNK_SIZE = 8 << 20


def _key(h):
    """Widen a readable stand-in like "dead-beef" to a real 33-byte chunk key:
    two 16-character halves."""
    a, b = h.split("-")
    return a.ljust(16, "0") + "-" + b.ljust(16, "0")


def _chunk_key(h):
    """Where the store holds chunk [h] — sharded, as handler.chunk_key builds it."""
    key = _key(h)
    return CHUNK_PREFIX + key[:3] + "/" + key


def _file_body(name, chunks, mtime=1_700_000_000_000_000_000, symlink=None, size=None):
    if symlink is not None:
        chunks = []
        size = len(symlink)
    return manifest.encode(
        name=name,
        size=size if size is not None else sum(len(c[1]) for c in chunks),
        chunk_size=CHUNK_SIZE,
        mtime=mtime,
        created=mtime,
        h1=_slug(name),
        h2="0" * 16,
        symlink=symlink,
        keys=[_key(h) for h, _ in chunks],
    )


def put_file(s3, folder_id, name, chunks, **kw):
    """Write a file's chunks and its manifest under [folder_id]'s namespace.
    Returns the manifest key (for a file share's "key")."""
    for h, data in chunks:
        put(s3, _chunk_key(h), data)
    key = DOMAIN_PREFIX + folder_id + "/" + _slug(name)
    put(s3, key, _file_body(name, chunks, **kw))
    return key


def put_folder(s3, parent_id, name, child_id):
    """Write a folder marker naming [child_id] under [parent_id]'s namespace."""
    key = DOMAIN_PREFIX + parent_id + "/" + _slug(name)
    put(s3, key, json.dumps({"dir": True, "name": name, "id": child_id}).encode())
    return child_id


def put_dirty(s3, folder_id, name):
    put(s3, DOMAIN_PREFIX + folder_id + "/" + _slug(name),
        json.dumps({"v": 1, "name": name, "dirty": True}).encode())


def ns(folder_id):
    return DOMAIN_PREFIX + folder_id + "/"


def share_manifest(s3, sid, doc):
    # sid is a hex token; the manifest lives directly at PREFIX + token.
    put(s3, PREFIX + sid, json.dumps(doc).encode())
    return sid


def file_share(s3, sid, key, filename, expires=9_999_999_999):
    return share_manifest(s3, sid, {
        "v": 1, "domain": DOMAIN, "type": "file", "key": key,
        "filename": filename, "expires": expires,
    })


def dir_share(s3, sid, dir_id, filename="folder.zip", expires=9_999_999_999):
    return share_manifest(s3, sid, {
        "v": 1, "domain": DOMAIN, "type": "dir", "folderId": dir_id,
        "filename": filename, "expires": expires,
    })


def key_from_url(url):
    from urllib.parse import urlparse, unquote

    key = unquote(urlparse(url).path).lstrip("/")
    if key.startswith(BUCKET + "/"):  # path-style vs virtual-hosted
        key = key[len(BUCKET) + 1:]
    return key


def fetch_url(s3, url):
    return s3.get_object(Bucket=BUCKET, Key=key_from_url(url))["Body"].read()


def follow(s3, resp):
    """Given a 302, fetch the cached object the presigned URL points at."""
    assert resp["statusCode"] == 302, resp
    key = key_from_url(resp["headers"]["Location"])
    return s3.get_object(Bucket=BUCKET, Key=key)["Body"].read(), key


@pytest.fixture
def s3():
    with mock_aws():
        c = boto3.client("s3", region_name="us-east-1")
        c.create_bucket(Bucket=BUCKET)
        yield c


# ── File shares ───────────────────────────────────────────────────────────────


def test_missing_chunk_is_clean_error(s3):
    # A file whose manifest references a chunk that isn't on the backend must
    # yield a clean 502, not an unhandled 500.
    h = load_handler()
    key = put_file(s3, "r", "gone.bin", [("dead-beef", b"data")])
    s3.delete_object(Bucket=BUCKET, Key=_chunk_key("dead-beef"))
    tok = file_share(s3, "beef", key, "gone.bin")
    resp = h.handler(event(tok), None)
    assert resp["statusCode"] == 502, resp


def test_multi_chunk_file(s3):
    h = load_handler()
    part0 = b"A" * (8 << 20)  # 8 MiB, satisfies multipart minimum
    part1 = b"B" * 1000
    key = put_file(s3, "r", "big.bin",
                   [("aaaa-0000", part0), ("bbbb-1111", part1)])
    tok = file_share(s3, "a1", key, "big.bin")
    body, cache_key = follow(s3, h.handler(event(tok), None))
    assert body == part0 + part1
    # Second GET must not rebuild.
    before = s3.head_object(Bucket=BUCKET, Key=cache_key)["LastModified"]
    follow(s3, h.handler(event(tok), None))
    after = s3.head_object(Bucket=BUCKET, Key=cache_key)["LastModified"]
    assert before == after


def test_single_chunk_file(s3):
    h = load_handler()
    key = put_file(s3, "r", "small.txt", [("cccc-2222", b"hello")])
    tok = file_share(s3, "a2", key, "small.txt")
    body, _ = follow(s3, h.handler(event(tok), None))
    assert body == b"hello"


def test_single_file_share_downloads(s3):
    # A file share's /{token} redirects straight to the download.
    h = load_handler()
    key = put_file(s3, "r", "one.txt", [("kkkk-6666", b"hi")])
    tok = file_share(s3, "a5", key, "one.txt")
    body, _ = follow(s3, h.handler(event(tok), None))
    assert body == b"hi"


def test_media_file_share_opens_the_viewer(s3):
    h = load_handler()
    name = "</script>.mp3"
    key = put_file(s3, "r", name, [("mmmm-8888", b"audiodata")])
    tok = file_share(s3, "a7", key, name)
    for accept in (None, "*/*", "image/*,*/*;q=0.8"):
        resp = h.handler(event(tok, accept=accept), None)
        assert "attachment" in resp["headers"]["Location"]
        assert resp["headers"]["Vary"] == "Accept, User-Agent"
        assert follow(s3, resp)[0] == b"audiodata"
    page = h.handler(event(tok, accept=BROWSER), None)
    assert page["statusCode"] == 200
    assert page["headers"]["Vary"] == "Accept, User-Agent"
    assert "text/html" in page["headers"]["Content-Type"]
    assert page["headers"]["Referrer-Policy"] == "no-referrer"
    assert '"file": true' in page["body"]
    assert "Shared file" in page["body"]
    assert "</script>.mp3" not in page["body"]
    doc = json.loads(h.handler(event(tok, "f", {"json": "1"}), None)["body"])
    assert doc["contentType"] == "audio/mpeg" and doc["size"] == 9
    assert "inline" in doc["url"]
    assert fetch_url(s3, doc["url"]) == b"audiodata"
    body, _ = follow(s3, h.handler(event(tok, "f"), None))
    assert body == b"audiodata"
    resp = h.handler(event(tok, "download"), None)
    assert "attachment" in resp["headers"]["Location"]
    assert follow(s3, resp)[0] == b"audiodata"


def test_link_file_share_opens_the_page(s3):
    h = load_handler()
    assert {h.PREVIEW_KINDS[e] for e in ("url", "webloc", "desktop")} == {"link"}
    body = b"[InternetShortcut]\r\nURL=https://example.org/\r\n"
    key = put_file(s3, "r", "Song Book.url", [("llll-8888", body)])
    tok = file_share(s3, "a8", key, "Song Book.url")
    assert h.handler(event(tok, accept=BROWSER), None)["statusCode"] == 200
    assert "attachment" in h.handler(event(tok), None)["headers"]["Location"]


def test_link_preview_fetcher_gets_the_page(s3):
    h = load_handler()
    key = put_file(s3, "r", "clip.mp4", [("pppp-c1", b"video")])
    tok = file_share(s3, "c1", key, "clip.mp4")
    whatsapp = {"user-agent": "WhatsApp/2.24.1.6 A"}
    page = h.handler(event(tok, accept="*/*", headers=whatsapp), None)
    assert page["statusCode"] == 200 and "text/html" in page["headers"]["Content-Type"]
    assert page["headers"]["Cache-Control"] == "private"
    assert f'property="og:image" content="https://localhost/{tok}/preview"' in page["body"]
    page = h.handler(
        event(tok, accept=BROWSER, headers={
            "host": "abc.lambda-url.example", "x-forwarded-host": "files.example, edge"}),
        None,
    )
    assert f'content="https://files.example/{tok}/preview"' in page["body"]
    resp = h.handler(event(tok, headers={"user-agent": "curl/8.0"}), None)
    assert resp["statusCode"] == 302


def test_preview_image(s3):
    import base64

    h = load_handler()
    key = put_file(s3, "r", "clip.mp4", [("pppp-c2", b"video")])
    tok = file_share(s3, "c2", key, "clip.mp4")

    def preview():
        r = h.handler(event(tok, "preview"), None)
        assert r["statusCode"] == 200 and r["isBase64Encoded"]
        return r["headers"]["Content-Type"], base64.b64decode(r["body"])

    card = open(os.path.join(os.path.dirname(__file__), "share-card.png"), "rb").read()
    assert preview() == ("image/png", card)
    put(s3, PREFIX + "cache/d/" + tok + ".jpg", jpeg(800, 450))
    assert preview() == ("image/jpeg", jpeg(800, 450))
    put(s3, PREFIX + "cache/d/" + tok + ".jpg", jpeg(640, 480))
    assert preview() == ("image/png", card)
    assert h.handler(event("ffff", "preview"), None)["statusCode"] == 404


def test_preview_image_check():
    h = load_handler()
    assert h.valid_preview(jpeg(800, 450))
    assert h.valid_preview(jpeg(450, 800, marker=0xC2))
    assert h.valid_preview(jpeg(800, 300))
    for bad in (
        jpeg(800, 299), jpeg(801, 450), jpeg(640, 480),
        jpeg(800, 450, marker=0xC3), jpeg(800, 450, marker=0xC9),
        jpeg(800, 450, precision=12),
        jpeg(800, 450, pad=h.PREVIEW_MAX_BYTES - 30),
        jpeg(800, 450)[:-2],
        b"\x89PNG" + jpeg(800, 450)[4:],
        jpeg(800, 450)[:6] + b"\xff\xf0" + jpeg(800, 450)[8:],
        b"\xff\xd8\xff\xda\x00\x02" + jpeg(800, 450)[6:],
    ):
        assert not h.valid_preview(bad)


def test_media_file_share_of_too_many_parts_has_no_page(s3):
    h = load_handler()
    h.MAX_PARTS = 1
    key = put_file(
        s3, "r", "big.mp4", [("nnnn-9999", b"x" * 5), ("nnnn-999a", b"y" * 5)]
    )
    tok = file_share(s3, "a9", key, "big.mp4")
    assert h.handler(event(tok, accept=BROWSER), None)["statusCode"] == 413
    assert h.handler(event(tok), None)["statusCode"] == 413


def test_pdf_opens_the_viewer_and_text_downloads(s3):
    h = load_handler()
    key = put_file(s3, "r", "doc.pdf", [("oooo-b1", b"bytes")])
    page = h.handler(event(file_share(s3, "b1", key, "doc.pdf"), accept=BROWSER), None)
    assert page["statusCode"] == 200 and '"file": true' in page["body"]
    key = put_file(s3, "r", "notes.txt", [("oooo-b2", b"bytes")])
    resp = h.handler(event(file_share(s3, "b2", key, "notes.txt")), None)
    assert "attachment" in resp["headers"]["Location"]


def test_unknown_share_type(s3):
    h = load_handler()
    tok = share_manifest(s3, "b3", {
        "v": 1, "domain": DOMAIN, "type": "link", "filename": "x.mp3",
        "expires": 9_999_999_999,
    })
    assert h.handler(event(tok), None)["statusCode"] == 400


def test_a_domain_names_one_key_segment(s3):
    # The domain names the cache the function writes into.
    h = load_handler()
    key = put_file(s3, "r", "a.bin", [("oooo-b3", b"bytes")])
    for sid, domain in (("b4", "../x"), ("b5", "a/b"), ("b6", ".."), ("b7", "")):
        tok = share_manifest(s3, sid, {
            "v": 1, "domain": domain, "type": "file", "key": key,
            "filename": "a.bin", "expires": 9_999_999_999,
        })
        assert h.handler(event(tok, "download"), None)["statusCode"] == 502


def test_media_file_share_without_its_file(s3):
    h = load_handler()
    tok = file_share(s3, "a8", DOMAIN_PREFIX + "r/gone", "gone.mp4")
    assert h.handler(event(tok, accept=BROWSER), None)["statusCode"] == 404
    assert h.handler(event(tok), None)["statusCode"] == 404


def test_max_bytes_does_not_bound_a_file(s3):
    h = load_handler(max_bytes=100)
    key = put_file(s3, "r", "big.bin", [("llll-7777", b"x" * 500)])
    tok = file_share(s3, "a6", key, "big.bin")
    body, _ = follow(s3, h.handler(event(tok, "download"), None))
    assert body == b"x" * 500
    put_file(s3, "d3", "big.bin", [("llll-7778", b"y" * 500)])
    tok = dir_share(s3, "a5", "d3")
    body, _ = follow(s3, h.handler(event(tok, "f", {"path": "big.bin"}), None))
    assert body == b"y" * 500


def test_max_parts_bounds_a_file(s3):
    h = load_handler()
    h.MAX_PARTS = 1
    key = put_file(s3, "r", "two.bin", [("llll-7779", b"a"), ("llll-777a", b"b")])
    tok = file_share(s3, "a4", key, "two.bin")
    assert h.handler(event(tok, "download"), None)["statusCode"] == 413


# ── Directory shares ──────────────────────────────────────────────────────────


def _folder_share(s3, sid="af"):
    # alb/{cover.jpg, song.mp3, live/track.flac}
    put_file(s3, "alb", "cover.jpg", [("iiii-4444", b"\xff\xd8imgdata")])
    put_file(s3, "alb", "song.mp3", [("jjjj-5555", b"audiodata")])
    put_folder(s3, "alb", "live", "live")
    put_file(s3, "live", "track.flac", [("kkkk-1234", b"livedata")])
    return dir_share(s3, sid, "alb", "alb.zip")


def test_browse_page(s3):
    # The page is lazy: it carries the title but not the (unlisted) entries.
    h = load_handler()
    tok = _folder_share(s3)
    resp = h.handler(event(tok), None)
    assert resp["statusCode"] == 200
    assert "text/html" in resp["headers"]["Content-Type"]
    assert "alb" in resp["body"]
    assert '"file": true' not in resp["body"]
    assert "cover.jpg" not in resp["body"]  # only fetched via /list


def test_dir_list_root_and_subdir(s3):
    h = load_handler()
    tok = _folder_share(s3)
    doc = json.loads(h.handler(event(tok, "list", {"path": ""}), None)["body"])
    assert doc["dirs"] == ["live"]
    names = [f["name"] for f in doc["files"]]
    assert names == ["cover.jpg", "song.mp3"]  # sorted
    sizes = {f["name"]: f["size"] for f in doc["files"]}
    assert sizes["cover.jpg"] == len(b"\xff\xd8imgdata")
    assert sizes["song.mp3"] == len(b"audiodata")
    # Navigate into the subdir.
    sub = json.loads(h.handler(event(tok, "list", {"path": "live"}), None)["body"])
    assert sub["dirs"] == []
    assert [f["name"] for f in sub["files"]] == ["track.flac"]


def test_dir_per_file_json_and_redirect(s3):
    h = load_handler()
    tok = _folder_share(s3)
    resp = h.handler(event(tok, "f", {"path": "cover.jpg", "json": "1"}), None)
    assert resp["statusCode"] == 200
    doc = json.loads(resp["body"])
    assert doc["contentType"] == "image/jpeg"
    assert fetch_url(s3, doc["url"]) == b"\xff\xd8imgdata"
    cache_key = key_from_url(doc["url"])
    before = s3.head_object(Bucket=BUCKET, Key=cache_key)["LastModified"]
    # Redirect form reuses the content-addressed cache.
    body, key2 = follow(s3, h.handler(event(tok, "f", {"path": "cover.jpg"}), None))
    assert body == b"\xff\xd8imgdata" and key2 == cache_key
    after = s3.head_object(Bucket=BUCKET, Key=cache_key)["LastModified"]
    assert before == after
    # A nested file resolves through its path.
    body, _ = follow(s3, h.handler(event(tok, "f", {"path": "live/track.flac"}), None))
    assert body == b"livedata"


def test_hls_playlist_through_p(s3):
    h = load_handler()
    tok = _folder_share(s3)
    playlist = b"#EXTM3U\n#EXTINF:6,\nseg 0.ts\n#EXT-X-ENDLIST\n"
    put_folder(s3, "alb", "my show", "show")
    put_file(s3, "show", "index.m3u8", [("llll-6666", playlist)])
    put_file(s3, "show", "seg 0.ts", [("mmmm-7777", b"tsdata")])
    assert h.PREVIEW_KINDS["m3u8"] == "hls"
    # The playlist is answered in place, so its relative URIs stay in the share.
    resp = h.handler(event(tok, "p/my%20show/index.m3u8"), None)
    assert resp["statusCode"] == 200, resp
    assert resp["headers"]["Content-Type"] == "application/vnd.apple.mpegurl"
    assert base64.b64decode(resp["body"]) == playlist
    assert resp["headers"]["Content-Disposition"].startswith("inline;")
    # What the player resolves "seg 0.ts" to: a redirect, as for `f`.
    body, _ = follow(s3, h.handler(event(tok, "p/my%20show/seg%200.ts"), None))
    assert body == b"tsdata"
    assert h.handler(event(tok, "p/my%20show/nope.ts"), None)["statusCode"] == 404
    assert h.handler(event(tok, "p/%2E%2E/x"), None)["statusCode"] == 400
    assert h.handler(event(tok, "p/%ff"), None)["statusCode"] == 400
    assert h.handler(event(tok, "p/%zz"), None)["statusCode"] == 400
    assert h.handler(event(tok, "p"), None)["statusCode"] == 400


def test_gcp_adapter_keeps_the_path_as_sent(s3):
    from types import SimpleNamespace

    h = load_handler()
    tok = _folder_share(s3)
    put_folder(s3, "alb", "a", "fa")
    put_file(s3, "fa", "b.ts", [("qqqq-2222", b"slashed")])

    def get(raw):
        return h.gcp_handler(
            SimpleNamespace(
                path=urllib.parse.unquote(raw), environ={"RAW_URI": raw + "?x=1"},
                args={}, headers={},
            )
        )

    # An escaped "/" stays in its name, as in the request (§A9.3).
    assert get("/%s/p/a%%2Fb.ts" % tok)[1] == 404
    assert get("/%s/p/a/b.ts" % tok)[1] == 302


def test_ts_type_from_its_first_bytes(s3):
    h = load_handler()
    tok = _folder_share(s3)
    packets = b"".join(b"\x47" + bytes(187) for _ in range(3))
    put_file(s3, "alb", "seg.ts", [("rrrr-3333", packets)])
    put_file(s3, "alb", "short.ts", [("ssss-4444", b"\x47abc")])
    put_file(s3, "alb", "app.ts", [("tttt-5555", b"G" * 188 + b"x")])
    ctype = lambda name: json.loads(
        h.handler(event(tok, "f", {"path": name, "json": "1"}), None)["body"]
    )["contentType"]
    assert ctype("seg.ts") == "video/mp2t"
    assert ctype("short.ts") == "video/mp2t"
    assert ctype("app.ts") == "text/plain; charset=utf-8"
    assert h.PREVIEW_KINDS["ts"] == "text"
    # No listed offset inside the file: every one that is matches.
    h.SIGNATURES["zz"] = {"type": "x/y", "bytes": {"500": 1}}
    put_file(s3, "alb", "a.zz", [("wwww-8888", b"tiny")])
    assert ctype("a.zz") == "x/y"
    # An unknown type stays unknown, and the signed URL names none (§A9.3).
    put_file(s3, "alb", "blob.bin", [("xxxx-9999", b"data")])
    doc = json.loads(h.handler(event(tok, "f", {"path": "blob.bin", "json": "1"}), None)["body"])
    assert doc["contentType"] is None
    assert "response-content-type" not in doc["url"]


def test_folder_view_is_live(s3):
    h = load_handler()
    tok = _folder_share(s3)
    get = lambda name: h.handler(event(tok, "p/" + name), None)["statusCode"]
    key = put_file(s3, "alb", "one.ts", [("uuuu-6666", b"1")])
    assert get("one.ts") == 302
    put_file(s3, "alb", "two.ts", [("vvvv-7777", b"2")])
    assert get("two.ts") == 302
    s3.delete_object(Bucket=BUCKET, Key=key)
    assert get("one.ts") == 404



def test_hls_playlist_too_large(s3):
    h = load_handler()
    tok = _folder_share(s3)
    h.PLAYLIST_MAX_BYTES = 4
    put_file(s3, "alb", "big.m3u8", [("nnnn-8888", b"#EXTM3U")])
    assert h.handler(event(tok, "p/big.m3u8"), None)["statusCode"] == 413
    # Refused before it is assembled.
    assert not s3.list_objects_v2(Bucket=BUCKET, Prefix=h.CACHE_PREFIX).get("Contents")


def test_hls_file_share_downloads(s3):
    h = load_handler()
    key = put_file(s3, "alb", "a.m3u8", [("oooo-9999", b"#EXTM3U\n")])
    tok = file_share(s3, "ae", key, "a.m3u8")
    resp = h.handler(event(tok, accept=BROWSER), None)
    assert resp["statusCode"] == 302


def test_dir_missing_file(s3):
    h = load_handler()
    tok = _folder_share(s3)
    assert h.handler(event(tok, "f", {"path": "nope.txt"}), None)["statusCode"] == 404


def test_dir_path_traversal_rejected(s3):
    h = load_handler()
    tok = _folder_share(s3)
    assert h.handler(event(tok, "f", {"path": "../secret"}), None)["statusCode"] == 400
    assert h.handler(event(tok, "list", {"path": "a/../.."}), None)["statusCode"] == 400


def test_dir_download_zip(s3):
    h = load_handler()
    put_file(s3, "d", "a.txt", [("dddd-3333", b"aaa")])
    put_folder(s3, "d", "sub", "sub")
    put_file(s3, "sub", "inner.txt", [("eeee-4444", b"in")])
    put_file(s3, "d", "link", [], symlink="a.txt")
    put_folder(s3, "d", "empty", "empty")  # empty subfolder: marker, no children
    put_dirty(s3, "d", "wip.txt")  # mid-upload, must be skipped
    tok = dir_share(s3, "a3", "d", "d.zip")
    body, _ = follow(s3, h.handler(event(tok, "download"), None))
    zf = zipfile.ZipFile(io.BytesIO(body))
    names = set(zf.namelist())
    # Entries are rooted under the folder name for a clean unzip; empty dirs and
    # dirty files are not written.
    assert names == {"d/a.txt", "d/sub/inner.txt", "d/link"}
    assert zf.read("d/a.txt") == b"aaa"
    assert zf.read("d/link") == b"a.txt"
    assert (zf.getinfo("d/link").external_attr >> 16) == 0xA1FF


def test_dir_download_cached(s3):
    h = load_handler()
    tok = _folder_share(s3)
    _, cache_key = follow(s3, h.handler(event(tok, "download"), None))
    before = s3.head_object(Bucket=BUCKET, Key=cache_key)["LastModified"]
    follow(s3, h.handler(event(tok, "download"), None))
    after = s3.head_object(Bucket=BUCKET, Key=cache_key)["LastModified"]
    assert before == after


def test_cached_artifacts_live_under_the_cache_prefix(s3):
    # Everything the Lambda assembles goes in one droppable subtree, and nothing
    # but the share manifest itself sits directly under SHARES_PREFIX — which is
    # what lets `tsync share --clear-cache` delete by prefix.
    h = load_handler()
    tok = _folder_share(s3)
    _, zip_key = follow(s3, h.handler(event(tok, "download"), None))
    _, file_key = follow(
        s3, h.handler(event(tok, "f", {"path": "song.mp3"}), None)
    )
    # The domain's cache, which a listener confines to the domain's route.
    assert zip_key == PREFIX + "cache/" + DOMAIN + "/" + tok + ".data"
    # A folder's file is cached under its share's token, so it goes with it.
    assert file_key.startswith(PREFIX + "cache/" + DOMAIN + "/" + tok + "/")
    under_shares = [
        k["Key"]
        for k in s3.list_objects_v2(Bucket=BUCKET, Prefix=PREFIX)["Contents"]
        if not k["Key"].startswith(PREFIX + "cache/")
    ]
    assert under_shares == [PREFIX + tok]


def test_max_bytes_zip(s3):
    h = load_handler(max_bytes=100)
    put_file(s3, "d2", "a", [("mmmm-8888", b"y" * 80)], size=80)
    put_file(s3, "d2", "b", [("nnnn-9999", b"z" * 80)], size=80)
    tok = dir_share(s3, "a7", "d2", "d2.zip")
    assert h.handler(event(tok, "download"), None)["statusCode"] == 413


def test_reserved_char_name(s3):
    # Names live in the manifest body, so reserved chars need no encoding: the
    # browse lists the raw name and serves it by matching that name.
    h = load_handler()
    name = "a&b = c.txt"
    put_file(s3, "enc", name, [("qqqq-5678", b"payload")])
    tok = dir_share(s3, "ae", "enc", "enc.zip")
    doc = json.loads(h.handler(event(tok, "list", {"path": ""}), None)["body"])
    assert [f["name"] for f in doc["files"]] == [name]
    body, _ = follow(s3, h.handler(event(tok, "f", {"path": name}), None))
    assert body == b"payload"


def test_utf8_disposition_is_ascii(s3):
    # A name with an NFD accent + '&' must produce an ASCII Content-Disposition
    # (raw UTF-8 there makes S3 400); the accent goes in RFC 5987 filename*.
    from urllib.parse import urlparse, parse_qs
    h = load_handler()
    name = "Café & Co.mp3"  # NFD e + combining acute
    put_file(s3, "u", name, [("pppp-0002", b"snd")])
    tok = dir_share(s3, "a8", "u", "u.zip")
    resp = h.handler(event(tok, "f", {"path": name, "json": "1"}), None)
    assert resp["statusCode"] == 200
    url = json.loads(resp["body"])["url"]
    disp = parse_qs(urlparse(url).query)["response-content-disposition"][0]
    disp.encode("ascii")  # must not raise
    assert "filename*=UTF-8''" in disp


# ── Errors ───────────────────────────────────────────────────────────────────


def test_expired(s3):
    h = load_handler()
    tok = file_share(s3, "a4", DOMAIN_PREFIX + "r/x", "x", expires=1)
    assert h.handler(event(tok), None)["statusCode"] == 410


def test_unsupported_manifest_version(s3):
    h = load_handler()
    tok = share_manifest(s3, "a7", {
        "v": 2, "domain": DOMAIN, "type": "file", "key": DOMAIN_PREFIX + "r/x",
        "filename": "x", "expires": 9_999_999_999,
    })
    assert h.handler(event(tok), None)["statusCode"] == 502


def test_expired_on_subroute(s3):
    h = load_handler()
    tok = dir_share(s3, "a9", "gone", "x.zip", expires=1)
    assert h.handler(event(tok, "list", {"path": ""}), None)["statusCode"] == 410


def test_unknown_id(s3):
    h = load_handler()
    # Well-formed hex id that was never written -> not found.
    assert h.handler(event("deadbeef"), None)["statusCode"] == 404


def test_garbage_token(s3):
    h = load_handler()
    # Non-hex tokens can't name a key under the prefix -> bad token.
    assert h.handler(event("secret"), None)["statusCode"] == 400
    assert h.handler({"rawPath": "/@@@@"}, None)["statusCode"] == 400
