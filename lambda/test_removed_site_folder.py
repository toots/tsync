"""A site whose folder is removed is removed by a request to either host or by
the sweep, while one whose folder cannot be read keeps its copy
(object-store-common §6):

    pytest lambda/test_removed_site_folder.py
"""

from test_handler import BUCKET, DOMAIN_PREFIX, PREFIX
from test_site import (  # noqa: F401
    SHARE_HOST,
    SITES_DOMAIN,
    TOKEN,
    load_handler,
    on,
    published,
    s3,
    site_folder,
    site_share,
    sites_env,
)

ANCHOR = DOMAIN_PREFIX + "site/.tsync-parent"


def publish(s3, h, token=TOKEN):
    site_share(s3, token)
    assert h.handler(on(SHARE_HOST, "/" + token), None)["statusCode"] == 302
    assert published(s3, token)


def test_the_share_host_removes_a_site_whose_folder_is_removed(s3):
    h = load_handler()
    site_folder(s3)
    publish(s3, h)
    s3.delete_object(Bucket=BUCKET, Key=ANCHOR)
    assert h.handler(on(SHARE_HOST, "/" + TOKEN), None)["statusCode"] == 404
    assert published(s3) == []
    assert not h.object_exists(PREFIX + "cache/d/" + TOKEN + ".site")


def test_the_sites_domain_removes_a_site_whose_folder_is_removed(s3):
    h = load_handler()
    site_folder(s3)
    publish(s3, h)
    s3.delete_object(Bucket=BUCKET, Key=ANCHOR)
    assert h.handler(on(SITES_DOMAIN, "/%s/" % TOKEN), None)["statusCode"] == 404
    assert published(s3) == []
    assert not h.object_exists(PREFIX + "cache/d/" + TOKEN + ".site")


def test_the_sweep_removes_a_site_whose_folder_is_removed_and_keeps_an_unread_one(s3, monkeypatch):
    h = load_handler()
    site_folder(s3)
    publish(s3, h)
    anchor = h.anchor

    def unreachable(ns):
        raise ConnectionError()

    monkeypatch.setattr(h, "anchor", unreachable)
    assert h.handler({"sweep": True}, None) == {"removed": 0}
    monkeypatch.setattr(h, "anchor", anchor)
    s3.delete_object(Bucket=BUCKET, Key=ANCHOR)
    assert h.handler({"sweep": True}, None) == {"removed": 1}
    assert published(s3) == []
