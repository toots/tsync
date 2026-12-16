"""The share function's ZIP64 writer produces the archive of spec 01 §13 byte for
byte: the golden member set below is the one tests/unit/core_test.ml feeds
lib/core/zip.ml, whose output hashes to GOLDEN.

    pytest lambda/test_zip64.py
"""

import hashlib
import io
import time
import zipfile
import zlib

import zip64

GOLDEN = "553058a966b4e12ebc2e924a55db3544bc51b36bc8ad490b38b38bc741a5e6eb"
BINARY = bytes(i & 255 for i in range(300))
FILES = [
    ("d/text.txt", b"hello zip\n"),
    ("d/bin", BINARY),
    ("d/empty", b""),
    ("d/héllo ✓.txt", b"utf8\n"),
]


def golden_archive():
    members = [zip64.Member("d", dir=True)] + [
        zip64.Member(n, size=len(b)) for n, b in FILES
    ]
    layout = zip64.Layout(members)
    out, crcs = bytearray(), []
    for m, body in zip(members, [b""] + [b for _, b in FILES]):
        assert len(out) == layout.header[members.index(m)]
        out += zip64.local_header(m.name, m.mtime) + body
        crcs.append(zlib.crc32(body))
        out += zip64.descriptor(crcs[-1], len(body))
    assert len(out) == layout.central
    out += layout.tail(crcs)
    assert len(out) == layout.total
    return bytes(out)


def test_golden_archive_matches_the_ocaml_writer():
    body = golden_archive()
    assert len(body) == 1093
    assert hashlib.sha256(body).hexdigest() == GOLDEN
    zf = zipfile.ZipFile(io.BytesIO(body))
    assert zf.testzip() is None
    assert [zf.read(n) for n, _ in FILES] == [b for _, b in FILES]


def test_a_big_member_moves_its_sizes_to_the_zip64_field():
    small = zip64.Layout([zip64.Member("a", size=10)])
    big = zip64.Layout([zip64.Member("a", size=zip64.BIG)])
    assert big.central_size == small.central_size + zip64.CENTRAL_ZIP64


def test_a_time_past_what_dos_holds_is_masked_as_zip_ml_writes_it():
    y2200 = time.mktime((2200, 1, 2, 3, 4, 6, 0, 0, -1))
    assert zip64.dos_time(y2200) == (
        (3 << 11) | (4 << 5) | 3, ((220 << 9) | (1 << 5) | 2) & 0xFFFF)
    assert zip64.dos_time(1e30) == (0, 0x21)
    assert len(zip64.local_header("a", y2200)) == 30 + 1 + 20
