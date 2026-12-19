"""The image of a link's card on a domain whose server copied its logo beside
its tree (http-proxy §A4.6, §A9.8):

    pytest lambda/test_share_logo.py
"""

import base64
import os

from test_handler import (  # noqa: F401
    dir_share,
    event,
    file_share,
    jpeg,
    load_handler,
    put,
    put_file,
    s3,
    PREFIX,
)

LOGO_KEY = "p/d/share-logo"
CARD = open(os.path.join(os.path.dirname(__file__), "share-card.png"), "rb").read()


def png(width=800, height=420, size=0):
    b = b"\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR"
    b += width.to_bytes(4, "big") + height.to_bytes(4, "big")
    return b + b"x" * (size - len(b))


def preview(h, token):
    r = h.handler(event(token, "preview"), None)
    assert r["statusCode"] == 200 and r["isBase64Encoded"]
    return r["headers"]["Content-Type"], base64.b64decode(r["body"])


def test_the_logo_replaces_the_generic_image(s3):
    h = load_handler()
    token = dir_share(s3, "e1", "f")
    assert preview(h, token) == ("image/png", CARD)
    put(s3, LOGO_KEY, png())
    assert preview(h, token) == ("image/png", png())


def test_an_invalid_logo_is_ignored(s3):
    h = load_handler()
    token = dir_share(s3, "e2", "f")
    largest = png(size=h.PREVIEW_MAX_BYTES)
    for bad in (b"", jpeg(800, 450), png()[:20], png(width=299), png(height=299), png(height=1 << 31), largest + b"x"):
        put(s3, LOGO_KEY, bad)
        assert preview(h, token) == ("image/png", CARD)
    for good in (png(width=300, height=300), largest):
        put(s3, LOGO_KEY, good)
        assert preview(h, token) == ("image/png", good)


def test_a_shared_picture_keeps_its_own_preview(s3):
    h = load_handler()
    key = put_file(s3, "r", "clip.mp4", [("pppp-e3", b"video")])
    token = file_share(s3, "e3", key, "clip.mp4")
    put(s3, LOGO_KEY, png())
    put(s3, PREFIX + "cache/d/" + token + ".jpg", jpeg(800, 450))
    assert preview(h, token) == ("image/jpeg", jpeg(800, 450))
