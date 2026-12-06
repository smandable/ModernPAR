#!/usr/bin/env python3
"""Writes the hand-built RAR5 fixtures (see README.md) into the folder given.

Every entry is stored (no compression), following RARLAB's published RAR 5.0
archive format description. Only the standard library is used, and the output
is deterministic: re-running gives identical bytes.

    python3 -I make-handbuilt-rar5.py <folder>
"""

import struct
import sys
import unicodedata
import zlib
from pathlib import Path

SIGNATURE = b"Rar!\x1a\x07\x01\x00"
MTIME = 1764892800  # 2025-12-05 00:00:00 UTC, fixed for identical output
FILE_MODE = 0o100644
DIR_MODE = 0o040755
LINK_MODE = 0o120777
HOST_UNIX = 1


def vint(value):
    out = bytearray()
    while True:
        byte = value & 0x7F
        value >>= 7
        if value:
            out.append(byte | 0x80)
        else:
            out.append(byte)
            return bytes(out)


def block(kind, flags, body, extra=b"", data=None):
    """One header: CRC32, size, type, flags, [extra size], [data size], body, extra."""
    if extra:
        flags |= 0x01
    if data is not None:
        flags |= 0x02
    fields = vint(kind) + vint(flags)
    if extra:
        fields += vint(len(extra))
    if data is not None:
        fields += vint(len(data))
    fields += body + extra
    size = vint(len(fields))
    crc = zlib.crc32(size + fields) & 0xFFFFFFFF
    return struct.pack("<I", crc) + size + fields + (data or b"")


def main_header():
    return block(1, 0, vint(0))


def end_header():
    return block(5, 0, vint(0))


def entry_header(name, flags, size, mode, crc=None, extra=b"", data=None):
    body = vint(flags) + vint(size) + vint(mode) + struct.pack("<I", MTIME)
    if crc is not None:
        body += struct.pack("<I", crc)
    encoded = name.encode("utf-8")
    body += vint(0) + vint(HOST_UNIX) + vint(len(encoded)) + encoded
    return block(2, 0, body, extra=extra, data=data)


def file_entry(name, text, mode=FILE_MODE):
    data = text.encode("utf-8") if isinstance(text, str) else text
    crc = zlib.crc32(data) & 0xFFFFFFFF
    # 0x0002 mtime, 0x0004 CRC32
    return entry_header(name, 0x0006, len(data), mode, crc=crc, data=data)


def dir_entry(name, mode=DIR_MODE):
    # 0x0001 directory, 0x0002 mtime
    return entry_header(name, 0x0003, 0, mode, data=b"")


UNIX_SYMLINK = 1
HARD_LINK = 4
FILE_COPY = 5


def link_entry(name, target, kind=UNIX_SYMLINK, copied=b""):
    """A link: the target lives in a file system redirection record. A file
    copy carries the size of the file it copies and no data; UnRAR checks it
    against the CRC32 of that (empty) data."""
    encoded = target.encode("utf-8")
    record = vint(0x05) + vint(kind) + vint(0) + vint(len(encoded)) + encoded
    extra = vint(len(record)) + record
    mode = LINK_MODE if kind == UNIX_SYMLINK else FILE_MODE
    return entry_header(name, 0x0006, len(copied), mode, crc=0, extra=extra, data=b"")


def archive(entries):
    return SIGNATURE + main_header() + b"".join(entries) + end_header()


NFC = unicodedata.normalize("NFC", "café.txt")
NFD = unicodedata.normalize("NFD", "café.txt")

FIXTURES = {
    # Names a Mac disk treats as one: case twins, Unicode-form twins, a folder
    # whose name a file already has (with and without its own folder entry,
    # and with the folder entry after its contents), and a real entry that
    # uses the first number a renamed twin would take.
    "case-twins.rar": [
        file_entry("Readme.txt", "first readme\n"),
        file_entry("README.txt", "second readme\n"),
        file_entry(NFC, "nfc\n"),
        file_entry(NFD, "nfd\n"),
        file_entry("notes", "notes file\n"),
        dir_entry("NOTES"),
        file_entry("NOTES/inner.txt", "inner\n"),
        file_entry("logs", "logs file\n"),
        file_entry("LOGS/a.txt", "a\n"),
        dir_entry("LOGS"),
        file_entry("Docs/x.txt", "x\n"),
        file_entry("docs", "docs file\n"),
        file_entry("a.txt", "a lower\n"),
        file_entry("A.txt", "A upper\n"),
        file_entry("A 2.txt", "real A 2\n"),
    ],
    # One entry whose name is longer than a Mac file name may be (300 bytes):
    # it cannot be created, the entries around it can.
    "long-name.rar": [
        file_entry("first.txt", "first\n"),
        file_entry("n" * 296 + ".txt", "too long\n"),
        file_entry("last.txt", "last\n"),
    ],
    # A file, then a symlink of the same name, then a symlink twice: the later
    # links cannot take a name already used.
    "link-twins.rar": [
        file_entry("target.txt", "target\n"),
        file_entry("same", "a file\n"),
        link_entry("SAME", "target.txt"),
        link_entry("link", "target.txt"),
        link_entry("link", "target.txt"),
    ],
    # Links whose names leave a folder where the link would go (".", "d/.",
    # "d/.."): UnRAR cannot create them; the file after them can.
    "dot-links.rar": [
        file_entry("target.txt", "t\n"),
        dir_entry("d"),
        link_entry(".", "target.txt"),
        link_entry("d/..", "target.txt"),
        link_entry("d/.", "target.txt"),
        file_entry("after.txt", "a\n"),
    ],
    # A folder nobody may open (its entry after its contents, as RAR usually
    # stores folders) holding a file with no permissions.
    "locked-folder.rar": [
        file_entry("locked/f.txt", "x\n", mode=0o100000),
        dir_entry("locked", mode=0o040000),
        file_entry("b.txt", "b\n"),
    ],
    # Names with "." or empty parts inside, which UnRAR drops: each lands on
    # the same place as an earlier entry's name, or takes a number a renamed
    # twin would use; one is a symlink, which UnRAR writes by removing what
    # is already there.
    "dot-names.rar": [
        file_entry("a/b", "first b\n"),
        file_entry("a/./b", "second b\n"),
        file_entry("dir/x", "first x\n"),
        file_entry("DIR/./X", "second x\n"),
        file_entry("x/./y 2", "dotted y 2\n"),
        file_entry("x/y", "y\n"),
        file_entry("x/Y", "Y\n"),
        file_entry("e/f", "first f\n"),
        file_entry("e//f", "second f\n"),
        file_entry("s/t", "real t\n"),
        link_entry("s/./t", "../a/b"),
    ],
    # Links and a copy whose target shares its name with a renamed twin: on
    # this disk the target's name would reach the other twin.
    "link-to-twin.rar": [
        file_entry("Readme.txt", "first readme\n"),
        file_entry("README.txt", "second readme\n"),
        link_entry("hard", "README.txt", kind=HARD_LINK),
        link_entry("copy", "README.txt", kind=FILE_COPY, copied=b"second readme\n"),
        link_entry("soft", "README.txt"),
        link_entry("hard-ok", "Readme.txt", kind=HARD_LINK),
        link_entry("copy-ok", "Readme.txt", kind=FILE_COPY, copied=b"first readme\n"),
        link_entry("soft-ok", "Readme.txt"),
    ],
    # Set-user-ID, set-group-ID and sticky modes.
    "special-modes.rar": [
        file_entry("suid", "u\n", mode=0o104755),
        file_entry("sgid", "g\n", mode=0o102755),
        file_entry("sticky/f.txt", "f\n"),
        dir_entry("sticky", mode=0o041777),
    ],
    # A folder named with "?" that nobody may open, stored before its file:
    # creating the file fails, and UnRAR then retries under a name with "_"
    # for "?", which is the name of an earlier entry.
    "retry-name.rar": [
        file_entry("lock_ed/f.txt", "real\n"),
        dir_entry("lock?ed", mode=0o040000),
        file_entry("lock?ed/f.txt", "locked\n"),
        file_entry("z.txt", "z\n"),
    ],
    # A path of 1,206 characters (each part short enough for a Mac disk):
    # longer than the 1,023 characters UnRAR's library hands over per name,
    # so its end is cut off; then two such paths that differ only after the
    # cut.
    "deep-name.rar": [
        file_entry("first.txt", "first\n"),
        file_entry(("d" * 200 + "/") * 6 + "f.txt", "deep\n"),
        file_entry(("d" * 200 + "/") * 6 + "g.txt", "deep too\n"),
        file_entry("last.txt", "last\n"),
    ],
    # The link chain UnRAR's own path checks guard against: each link points
    # up, and a file is written beneath both.
    "link-chain.rar": [
        link_entry("dir/lnk1", ".."),
        link_entry("dir/lnk1/lnk2", ".."),
        file_entry("dir/lnk1/lnk2/poc.txt", "poc\n"),
    ],
    # A link to "." and a file written beneath the link's name.
    "link-paths.rar": [
        link_entry("lnk", "."),
        file_entry("lnk/f.txt", "f\n"),
        file_entry("after.txt", "a\n"),
    ],
}


def rar3_stored_entry(name, data):
    """A RAR 1.5-4.x file header (stored, Unix host) and its data."""
    encoded = name.encode("utf-8")
    fields = (
        bytes([0x74])
        + struct.pack("<HH", 0x8000, 32 + len(encoded))
        + struct.pack("<IIBIIBBH", len(data), len(data), 3,
                      zlib.crc32(data) & 0xFFFFFFFF, 0x5B9A0000, 29, 0x30,
                      len(encoded))
        + struct.pack("<I", 0o100644)
        + encoded
    )
    return struct.pack("<H", zlib.crc32(fields) & 0xFFFF) + fields + data


def with_rar3_entry(original, entry):
    """A RAR 3.x archive with one more entry before its end-of-archive block."""
    end = original[-7:]
    assert end[2] == 0x7B, "expected an end-of-archive block"
    return original[:-7] + entry + end


# Built from a fixture already in this folder (see README.md).
DERIVED = {
    # rar3-partly-encrypted.rar plus a stored entry whose name is longer than
    # a Mac file name may be: a wrong password and a name the disk refuses in
    # one run.
    "rar3-partly-encrypted-long-name.rar": (
        "rar3-partly-encrypted.rar",
        rar3_stored_entry("n" * 296 + ".txt", b"too long\n"),
    ),
}


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: make-handbuilt-rar5.py <folder>")
    folder = Path(sys.argv[1])
    for name, entries in FIXTURES.items():
        (folder / name).write_bytes(archive(entries))
        print(name)
    for name, (source, entry) in DERIVED.items():
        (folder / name).write_bytes(with_rar3_entry((folder / source).read_bytes(), entry))
        print(name)


if __name__ == "__main__":
    main()
