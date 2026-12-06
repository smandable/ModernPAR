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
WINDOWS_SYMLINK = 2
JUNCTION = 3
HARD_LINK = 4
FILE_COPY = 5


def link_entry(name, target, kind=UNIX_SYMLINK, copied=b"", directory=False):
    """A link: the target lives in a file system redirection record. A file
    copy carries the size of the file it copies and no data; UnRAR checks it
    against the CRC32 of that (empty) data. `directory` also sets the entry's
    directory flag, which RAR 5 keeps apart from the redirection record."""
    encoded = target.encode("utf-8") if isinstance(target, str) else target
    record = vint(0x05) + vint(kind) + vint(0) + vint(len(encoded)) + encoded
    extra = vint(len(record)) + record
    mode = LINK_MODE if kind in (UNIX_SYMLINK, WINDOWS_SYMLINK, JUNCTION) else FILE_MODE
    flags = 0x0007 if directory else 0x0006
    return entry_header(name, flags, len(copied), mode, crc=0, extra=extra, data=b"")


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
    # Symlinks that also carry the directory flag, with a file written beneath
    # one of them: "d/l2" leads through "d/e/f/l1" to the folder above the
    # output, so "d/l2/victim.txt" would land beside the archive.
    "dir-link-escape.rar": [
        link_entry("d/e/f/l1", "../../.."),
        link_entry("d/l2", "e/f/l1/..", directory=True),
        file_entry("d/l2/victim.txt", "written through links\n"),
        file_entry("after.txt", "a\n"),
    ],
    # A symlink "a" to the folder "sub", marked as a folder, then "a/x": it
    # would land on the earlier "sub/x".
    "dir-link-inside.rar": [
        file_entry("sub/x", "first x\n"),
        link_entry("a", "sub", directory=True),
        file_entry("a/x", "second x\n"),
    ],
    # Link targets written with backslashes, which UnRAR reads as "/": a hard
    # link, a file copy, a Windows symlink (absolute form too) and a junction
    # to "d\A.txt", whose twin "d/a.txt" came first.
    "link-backslash.rar": [
        file_entry("d/a.txt", "first a\n"),
        file_entry("d/A.txt", "second a\n"),
        link_entry("hard", "d\\A.txt", kind=HARD_LINK),
        link_entry("copy", "d\\A.txt", kind=FILE_COPY, copied=b"second a\n"),
        link_entry("win", "d\\A.txt", kind=WINDOWS_SYMLINK),
        link_entry("win-abs", "\\??\\d\\A.txt", kind=WINDOWS_SYMLINK),
        link_entry("junction", "d\\A.txt", kind=JUNCTION),
        link_entry("hard-ok", "d\\a.txt", kind=HARD_LINK),
    ],
    # Folders whose names differ only in letter case or Unicode form are one
    # folder on a Mac disk; links name the file in the second spelling.
    "twin-folders.rar": [
        file_entry("Dir/a.txt", "first a\n"),
        file_entry("dir/a.txt", "second a\n"),
        link_entry("hard", "dir/a.txt", kind=HARD_LINK),
        link_entry("copy", "dir/a.txt", kind=FILE_COPY, copied=b"second a\n"),
        link_entry("soft", "dir/a.txt"),
        file_entry(unicodedata.normalize("NFC", "café") + "/b.txt", "nfc b\n"),
        file_entry(unicodedata.normalize("NFD", "café") + "/b.txt", "nfd b\n"),
        link_entry("hard-nfd", unicodedata.normalize("NFD", "café") + "/b.txt",
                   kind=HARD_LINK),
        link_entry("hard-ok", "Dir/a.txt", kind=HARD_LINK),
    ],
    # Links whose target leads through another link: "s" is a symlink to the
    # folder "t", whose twins "t/a.txt" and "t/A.txt" are one name here.
    "link-through-link.rar": [
        file_entry("t/a.txt", "first a\n"),
        file_entry("t/A.txt", "second a\n"),
        link_entry("s", "t"),
        link_entry("hard", "s/A.txt", kind=HARD_LINK),
        link_entry("copy", "s/A.txt", kind=FILE_COPY, copied=b"second a\n"),
        link_entry("soft", "s/A.txt"),
    ],
    # The same chain as dir-link-escape.rar without the directory flag, and a
    # hard link and a file copy whose target leads through it to a file beside
    # the archive.
    "link-escape-target.rar": [
        link_entry("d/e/f/l1", "../../.."),
        link_entry("d/l2", "e/f/l1/.."),
        link_entry("hard", "d/l2/somefile", kind=HARD_LINK),
        link_entry("copy", "d/l2/somefile", kind=FILE_COPY, copied=b"user data\n"),
        file_entry("after.txt", "a\n"),
    ],
    # Names a Windows disk refuses: characters it does not allow, a control
    # character, a trailing dot or space, in files and folders, beside a real
    # entry with the name the first would be written under elsewhere.
    # A "/" followed by a combining mark is still a "/" to UnRAR and the disk:
    # "d/./\u0301x" lands where "d/\u0301x" does, and the symlink
    # "d/\u0301l" is in the folder "d".
    # A link target holding an overlong NUL (C0 80): UnRAR's decoder makes it a
    # real NUL, so the DLL hands over only "x" while UnRAR itself reads the rest
    # and links, copies or points to "y".
    "link-nul.rar": [
        file_entry("x", "x data\n"),
        file_entry("y", "y data\n", mode=0o100600),
        link_entry("hard", b"x\xc0\x80/../y", kind=HARD_LINK),
        link_entry("copy", b"x\xc0\x80/../y", kind=FILE_COPY, copied=b"y data\n"),
        link_entry("soft", b"x\xc0\x80/../y"),
        file_entry("after.txt", "after\n"),
    ],
    # One top-level folder `d`, with symlinks that climb to the top of the
    # output and come back down into `d` (placed as "d 2" beside a user's own
    # `d`, they would lead into the user's folder), and one that stays in `d`.
    "link-through-top.rar": [
        file_entry("d/x", "inner\n"),
        link_entry("d/sub/l", "../../d/x"),
        link_entry("d/m", "../d/x"),
        link_entry("d/sub/ok", "../x"),
    ],
    "combining-slash.rar": [
        file_entry("t.txt", "top\n"),
        file_entry("d/\u0301x", "first\n"),
        file_entry("d/./\u0301x", "second\n"),
        link_entry("d/\u0301l", "t.txt"),
    ],
    "unusable-names.rar": [
        file_entry("q_.txt", "real q_\n"),
        file_entry("q?.txt", "question\n"),
        file_entry("c:d.txt", "colon\n"),
        file_entry('dq".txt', "quote\n"),
        file_entry("ctl\x01.txt", "control\n"),
        file_entry("dot.", "dot\n"),
        file_entry("sp ", "space\n"),
        file_entry("fold?/f.txt", "in folder\n"),
        file_entry("fold./g.txt", "in dotted folder\n"),
    ],
}


def rar3_stored_entry(name, data, mode=0o100644, directory=False):
    """A RAR 1.5-4.x file header (stored, Unix host) and its data. A symlink
    (mode 0o120777) keeps its target as its data; `directory` sets the
    dictionary bits that mark a folder."""
    if isinstance(data, str):
        data = data.encode("utf-8")
    encoded = name.encode("utf-8")
    fields = (
        bytes([0x74])
        + struct.pack("<HH", 0x8000 | (0x00E0 if directory else 0), 32 + len(encoded))
        + struct.pack("<IIBIIBBH", len(data), len(data), 3,
                      zlib.crc32(data) & 0xFFFFFFFF, 0x5B9A0000, 29, 0x30,
                      len(encoded))
        + struct.pack("<I", mode)
        + encoded
    )
    return struct.pack("<H", zlib.crc32(fields) & 0xFFFF) + fields + data


def rar3_block(kind, flags, body):
    fields = bytes([kind]) + struct.pack("<HH", flags, 7 + len(body)) + body
    return struct.pack("<H", zlib.crc32(fields) & 0xFFFF) + fields


def rar3_archive(entries):
    """A RAR 1.5-4.x archive: marker, main header, entries, end of archive."""
    return (b"Rar!\x1a\x07\x00" + rar3_block(0x73, 0, bytes(6)) + b"".join(entries)
            + rar3_block(0x7B, 0x4000, b""))


RAR3_FIXTURES = {
    # A symlink "d/k1" to "..", a symlink "d/\u0301v" to "k1/../victim" (beside
    # the archive), then a folder entry "d/./\u0301v" that names the same place
    # as the second link, with no permissions (and, in the -open form, all).
    "rar3-combining-link.rar": [
        rar3_stored_entry("d/k1", "..", mode=0o120777),
        rar3_stored_entry("d/\u0301v", "k1/../victim", mode=0o120777),
        rar3_stored_entry("d/./\u0301v", b"", mode=0o040000, directory=True),
        rar3_stored_entry("after.txt", "a\n"),
    ],
    "rar3-combining-link-open.rar": [
        rar3_stored_entry("d/k1", "..", mode=0o120777),
        rar3_stored_entry("d/\u0301v", "k1/../victim", mode=0o120777),
        rar3_stored_entry("d/./\u0301v", b"", mode=0o040777, directory=True),
        rar3_stored_entry("after.txt", "a\n"),
    ],
    # dir-link-escape.rar in RAR 1.5-4.x form: symlinks whose folder bits are
    # set too.
    "rar3-dir-link-escape.rar": [
        rar3_stored_entry("d/e/f/l1", "../../..", mode=0o120777),
        rar3_stored_entry("d/l2", "e/f/l1/..", mode=0o120777, directory=True),
        rar3_stored_entry("d/l2/victim.txt", "written through links\n"),
        rar3_stored_entry("after.txt", "a\n"),
    ],
}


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
    for name, entries in RAR3_FIXTURES.items():
        (folder / name).write_bytes(rar3_archive(entries))
        print(name)
    for name, (source, entry) in DERIVED.items():
        (folder / name).write_bytes(with_rar3_entry((folder / source).read_bytes(), entry))
        print(name)


if __name__ == "__main__":
    main()
