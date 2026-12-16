"""ZIP64 archives in the format of spec 01 §13, the one lib/core/zip.ml streams.

Every size is known before the first byte, so [Layout] places each member's
header, data and descriptor, and the central directory, from the member list
alone; only the CRCs wait for the data. archive.py cuts that byte sequence into
parts and regenerates any of it from a position and the CRCs before it.
"""

import struct
import time

HEADER_FIXED = 30 + 20  # local header and its ZIP64 extra field, name excluded
DESCRIPTOR = 24
CENTRAL_FIXED = 46
CENTRAL_ZIP64 = 28
END = 56 + 20 + 22  # ZIP64 end record, its locator, the classic end record
BIG = 0xFFFFFFFF


def dos_time(mtime):
    """(time, date) in local time; anything before 1980, or past what the
    platform can convert, is date 0x21, time 0. Both are masked to 16 bits, as
    lib/core/zip.ml writes them."""
    try:
        tm = time.localtime(mtime)
    except (OverflowError, ValueError, OSError):
        return 0, 0x21
    if tm.tm_year < 1980:
        return 0, 0x21
    return (
        ((tm.tm_hour << 11) | (tm.tm_min << 5) | (tm.tm_sec // 2)) & 0xFFFF,
        (((tm.tm_year - 1980) << 9) | (tm.tm_mon << 5) | tm.tm_mday) & 0xFFFF,
    )


def local_header(name, mtime):
    raw = name.encode()
    t, d = dos_time(mtime)
    return (
        struct.pack("<IHHHHHIIIHH", 0x04034B50, 45, 0x0808, 0, t, d, 0, 0, 0, len(raw), 20)
        + raw
        + struct.pack("<HHQQ", 1, 16, 0, 0)
    )


def descriptor(crc, size):
    return struct.pack("<IIQQ", 0x08074B50, crc, size, size)


def central_entry(m, crc, offset):
    raw = m.name.encode()
    big = m.size >= BIG or offset >= BIG
    t, d = dos_time(m.mtime)
    mode = (0o040000 | 0o755) << 16 | 0x10 if m.dir else (0o100000 | 0o644) << 16
    out = struct.pack(
        "<IHHHHHHIIIHHHHHII",
        0x02014B50, (3 << 8) | 45, 45, 0x0808, 0, t, d, crc,
        BIG if big else m.size, BIG if big else m.size,
        len(raw), CENTRAL_ZIP64 if big else 0, 0, 0, 0, mode,
        BIG if big else offset,
    ) + raw
    if big:
        out += struct.pack("<HHQQQ", 1, 24, m.size, m.size, offset)
    return out


def end_records(count, cd_start, cd_size):
    eocd64 = cd_start + cd_size
    return (
        struct.pack(
            "<IQHHIIQQQQ", 0x06064B50, 44, (3 << 8) | 45, 45, 0, 0,
            count, count, cd_size, cd_start,
        )
        + struct.pack("<IIQI", 0x07064B50, 0, eocd64, 1)
        + struct.pack(
            "<IHHHHIIH", 0x06054B50, 0, 0, min(count, 0xFFFF), min(count, 0xFFFF),
            min(cd_size, BIG), min(cd_start, BIG), 0,
        )
    )


class Member:
    """A folder (dir, no data) or a file, its name rooted as in the archive."""

    def __init__(self, name, dir=False, size=0, mtime=0.0):
        self.name = name + "/" if dir and not name.endswith("/") else name
        self.dir = dir
        self.size = size
        self.mtime = mtime


class Layout:
    """Where each member's header, data and descriptor start, and the archive's
    central directory and total size."""

    def __init__(self, members):
        self.members = members
        self.header = []
        self.data = []
        pos = 0
        for m in members:
            self.header.append(pos)
            pos += HEADER_FIXED + len(m.name.encode())
            self.data.append(pos)
            pos += m.size + DESCRIPTOR
        self.central = pos
        self.central_size = sum(
            CENTRAL_FIXED + len(m.name.encode())
            + (CENTRAL_ZIP64 if m.size >= BIG or off >= BIG else 0)
            for m, off in zip(members, self.header)
        )
        self.total = self.central + self.central_size + END

    def tail(self, crcs):
        """The central directory and the end records, once every CRC is known."""
        body = b"".join(
            central_entry(m, crc, off)
            for m, crc, off in zip(self.members, crcs, self.header)
        )
        return body + end_records(len(self.members), self.central, len(body))
