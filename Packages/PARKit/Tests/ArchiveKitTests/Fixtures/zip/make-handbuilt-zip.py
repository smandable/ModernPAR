#!/usr/bin/env python3
"""Writes the hand-built zip fixtures (see README.md) into the folder given.

Only the standard library is used, every entry is stored, and the output is
deterministic: re-running gives identical bytes.

    python3 -I make-handbuilt-zip.py <folder>
"""

import sys
import zipfile
from pathlib import Path

DATE = (2025, 12, 5, 0, 0, 0)


def entry(name, mode):
    info = zipfile.ZipInfo(name, date_time=DATE)
    info.create_system = 3  # Unix, so the mode below is read
    info.external_attr = (mode << 16) | (0x10 if mode >> 12 == 0o04 else 0)
    info.compress_type = zipfile.ZIP_STORED
    return info


def write(path, entries):
    with zipfile.ZipFile(path, "w") as archive:
        for name, mode, data in entries:
            archive.writestr(entry(name, mode), data)


FIXTURES = {
    # A "/" followed by a combining mark is still a "/" to libarchive and the
    # disk: "../\u0301x" climbs out, "/\u0301x" is absolute, and "l/\u0301y"
    # is beneath the symlink "l".
    "combining-slash.zip": [
        ("ok.txt", 0o100644, b"ok\n"),
        ("../\u0301x", 0o100644, b"escaped\n"),
        ("abs", 0o120777, "/\u0301x".encode()),
        ("sub/", 0o040755, b""),
        ("l", 0o120777, b"sub"),
        ("l/\u0301y", 0o100644, b"through link\n"),
    ],
}


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: make-handbuilt-zip.py <folder>")
    folder = Path(sys.argv[1])
    for name, entries in FIXTURES.items():
        write(folder / name, entries)
        print(name)


if __name__ == "__main__":
    main()
