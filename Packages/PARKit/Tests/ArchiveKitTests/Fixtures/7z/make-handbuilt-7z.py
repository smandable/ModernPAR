#!/usr/bin/env python3
"""Writes the hand-built 7z fixtures that bsdtar cannot make (see README.md).

Python 3 standard library only. Run from anywhere:

    python3 -I make-handbuilt-7z.py <output folder>

It is a minimal 7z writer: LZMA2 data (Python's lzma module, raw format), optionally behind
a branch-converter filter, solid or one folder per file. The "encrypted" fixtures carry 7-Zip's
AES-256 coder ID with filler bytes where the ciphertext would be; no real encryption is done,
which is enough to check that a reader refuses them before unpacking anything. Output is
deterministic (no timestamps are written)."""

import binascii
import lzma
import os
import struct
import sys

LZMA2 = b"\x21"
X86 = bytes.fromhex("03030103")
ARM = bytes.fromhex("03030501")
AES = bytes.fromhex("06f10701")
RISCV = b"\x0b"  # 7-Zip 24's RISC-V filter; libarchive 3.7.4 has no decoder for it
FILTERS = {"x86": (X86, lzma.FILTER_X86), "arm": (ARM, lzma.FILTER_ARM)}
DICT = 1 << 23
DICT_PROP = 22  # 7z's one-byte LZMA2 dictionary code for 8 MiB


def num(v):
    """7z variable-length UINT64."""
    if v < 0x80:
        return bytes([v])
    for n in range(1, 9):
        if n == 8 or v < (1 << (7 * (n + 1))):
            break
    if n == 8:
        return b"\xff" + struct.pack("<Q", v)
    first = (0xFF << (8 - n)) & 0xFF
    return bytes([first | (v >> (8 * n))]) + (v & ((1 << (8 * n)) - 1)).to_bytes(n, "little")


def crc(b):
    return binascii.crc32(b) & 0xFFFFFFFF


def coder(cid, props=None):
    out = bytes([len(cid) | (0x20 if props is not None else 0)]) + cid
    if props is not None:
        out += num(len(props)) + props
    return out


def folder_for(data, filt=None, aes=False, extra_coder=None):
    """(packed bytes, folder record, unpack size per coder output).

    Coder 0 produces the folder's output and each later coder feeds the one before it, the
    order 7-Zip writes and libarchive expects: LZMA2 then the branch filter (bound
    filter.in <- LZMA2.out), with AES, when present, reading the packed stream."""
    chain = [{"id": FILTERS[filt][1]}] if filt else []
    chain.append({"id": lzma.FILTER_LZMA2, "dict_size": DICT})
    packed = lzma.compress(data, format=lzma.FORMAT_RAW, filters=chain)
    coders = [coder(LZMA2, bytes([DICT_PROP]))]
    sizes = [len(data)]
    binds = []
    if filt or extra_coder:
        coders.append(coder(FILTERS[filt][0] if filt else extra_coder))
        sizes.append(len(data))
        binds.append((1, 0))
    if aes:
        # 7-Zip's AES coder properties: cycles power and salt/IV flags, then the IV.
        coders.append(coder(AES, bytes([0x13 | 0x40, 0x07]) + b"\x11" * 8))
        sizes.append(len(packed))
        binds.append((0, len(coders) - 1))
        packed = bytes(b ^ 0x5A for b in packed)  # filler, not encryption
        packed += b"\x00" * ((-len(packed)) % 16)
    rec = num(len(coders)) + b"".join(coders)
    for in_index, out_index in binds:
        rec += num(in_index) + num(out_index)
    return packed, rec, sizes


def streams_info(pack_pos, folders, substreams):
    """folders: (packed, record, sizes, crc or None); substreams: per folder [(size, crc)]."""
    out = b"\x06" + num(pack_pos) + num(len(folders)) + b"\x09"
    out += b"".join(num(len(f[0])) for f in folders) + b"\x00"
    out += b"\x07\x0b" + num(len(folders)) + b"\x00" + b"".join(f[1] for f in folders)
    out += b"\x0c" + b"".join(b"".join(num(s) for s in f[2]) for f in folders)
    if all(f[3] is not None for f in folders):
        out += b"\x0a\x01" + b"".join(struct.pack("<I", f[3]) for f in folders)
    out += b"\x00"
    if substreams is not None:
        out += b"\x08\x0d" + b"".join(num(len(s)) for s in substreams)
        sizes = b"".join(b"".join(num(x[0]) for x in s[:-1]) for s in substreams)
        if sizes:
            out += b"\x09" + sizes
        digests = [x[1] for s in substreams for x in s if len(s) > 1]
        if digests:
            out += b"\x0a\x01" + b"".join(struct.pack("<I", d) for d in digests)
        out += b"\x00"
    return out + b"\x00"


def bitvec(bits):
    out = bytearray((len(bits) + 7) // 8)
    for i, bit in enumerate(bits):
        if bit:
            out[i // 8] |= 0x80 >> (i % 8)
    return bytes(out)


def build(entries, solid=True, filt=None, aes_folders=(), aes_header=False, extra_coder=None,
          num_files=None, header_coder=None, coder_folders=None, damaged_folders=(),
          modes=None):
    """entries: (name, bytes) for files, (name, None) for directories.

    aes_folders: indexes of the folders that carry the AES coder (all folders when solid and
    0 is listed). num_files overrides the file count written in the header (a lying header).
    header_coder packs the header itself with LZMA2 plus that extra coder. When not solid,
    coder_folders limits extra_coder to those folder indexes, and damaged_folders get their
    packed bytes overwritten past the first few (the header still describes them). modes
    gives entries a Unix mode (name -> st_mode), stored the way p7zip does: 0x8000 plus the
    mode in the high 16 bits of the attribute."""
    files = [(n, d) for n, d in entries if d]
    folders = []
    subs = []
    if solid and files:
        blob = b"".join(d for _, d in files)
        p, r, s = folder_for(blob, filt, 0 in aes_folders, extra_coder)
        folders.append((p, r, s, None if len(files) > 1 else crc(blob)))
        subs.append([(len(d), crc(d)) for _, d in files])
    else:
        for i, (_, d) in enumerate(files):
            coder = extra_coder if coder_folders is None or i in coder_folders else None
            p, r, s = folder_for(d, filt, i in aes_folders, coder)
            if i in damaged_folders:
                p = p[:4] + b"\xff" * (len(p) - 4)
            folders.append((p, r, s, crc(d)))
            subs.append([(len(d), crc(d))])
    packed = b"".join(f[0] for f in folders)
    hdr = b"\x01"
    if folders:
        hdr += b"\x04" + streams_info(0, folders, subs)
    hdr += b"\x05" + num(len(entries) if num_files is None else num_files)
    empty = [not d for _, d in entries]
    if any(empty):
        v = bitvec(empty)
        hdr += b"\x0e" + num(len(v)) + v
        v2 = bitvec([d is not None for _, d in entries if not d])  # empty file, not a dir
        hdr += b"\x0f" + num(len(v2)) + v2
    names = b"\x00" + b"".join(
        n.encode("utf-16-le", "surrogatepass") + b"\x00\x00" for n, _ in entries)
    hdr += b"\x11" + num(len(names)) + names
    def attribute(n, d):
        base = 0x10 if d is None else 0x20
        if modes and n in modes:
            return base | 0x8000 | (modes[n] << 16)
        return base
    attrs = b"\x01\x00" + b"".join(struct.pack("<I", attribute(n, d)) for n, d in entries)
    hdr += b"\x15" + num(len(attrs)) + attrs
    hdr += b"\x00\x00"
    if aes_header or header_coder:
        p, r, s = folder_for(hdr, None, aes_header, header_coder)
        hdr = b"\x17" + streams_info(len(packed), [(p, r, s, crc(hdr))], None)
        packed += p
    start = struct.pack("<QQI", len(packed), len(hdr), crc(hdr))
    return b"7z\xbc\xaf\x27\x1c\x00\x04" + struct.pack("<I", crc(start)) + start + packed + hdr


# Bytes the x86 and ARM filters really transform (call/branch opcodes), so a reader that
# skipped the filter would produce different output.
CODE = bytes(range(256)) * 64 + b"\xe8\x00\x10\x00\x00" * 4000 + b"\x00\x00\x00\xeb" * 1000
NOTES = b"filtered fixture\n" * 50
ENTRIES = [("dir", None), ("dir/code.bin", CODE), ("dir/notes.txt", NOTES), ("empty.txt", b"")]

LATE_FAILURE = [
    ("first.txt", b"first file, complete\n" * 40),
    ("second.txt", bytes(range(256)) * 64),
    ("third.txt", b"third\n"),
]

FIXTURES = {
    "bcj-x86.7z": lambda: build(ENTRIES, filt="x86"),
    "bcj-arm.7z": lambda: build(ENTRIES, filt="arm"),
    "nonsolid.7z": lambda: build(ENTRIES, solid=False),
    "aes-data.7z": lambda: build(ENTRIES, aes_folders=(0,)),
    "aes-header.7z": lambda: build(ENTRIES, aes_header=True),
    # Not solid: dir/code.bin is plain, dir/notes.txt sits in an AES folder.
    "aes-partial.7z": lambda: build(ENTRIES, solid=False, aes_folders=(1,)),
    "unsupported-method.7z": lambda: build(
        [("plain.txt", b"0123456789\n" * 100)], extra_coder=RISCV),
    # The header itself sits behind the RISC-V filter: unsupported before any entry is read.
    "unsupported-header.7z": lambda: build(
        [("plain.txt", b"0123456789\n" * 100)], header_coder=RISCV),
    # Not solid: first.txt is fine, then second.txt's folder cannot be read (damaged data, or
    # a method libarchive lacks), then third.txt is never reached.
    "damaged-second-folder.7z": lambda: build(LATE_FAILURE, solid=False, damaged_folders=(1,)),
    "unsupported-second-folder.7z": lambda: build(
        LATE_FAILURE, solid=False, extra_coder=RISCV, coder_folders=(1,)),
    "bad-utf16.7z": lambda: build(
        [("ok.txt", b"ok\n"), ("bad\ud800name.txt", b"bad\n"), ("after.txt", b"after\n")]),
    # The unreadable name is the second entry; a real file is called "entry 2".
    "unnamed-collision.7z": lambda: build(
        [("entry 2", b"real\n"), ("bad\udc00name.txt", b"bad\n"), ("after.txt", b"after\n")]),
    "huge-count.7z": lambda: build(
        [("a.txt", b"a\n"), ("b.txt", b"b\n")], num_files=99_999_999),
    # Unix modes: a named pipe, a folder nobody may open holding a file with no
    # permissions, and an ordinary file.
    # A "/" followed by a combining mark is still a "/" to libarchive and the
    # disk: "../\u0301x" climbs out, "/\u0301x" is absolute, and "l/\u0301y"
    # is beneath the symlink "l".
    "combining-slash.7z": lambda: build(
        [("ok.txt", b"ok\n"), ("../\u0301x", b"escaped\n"), ("abs", "/\u0301x".encode()),
         ("sub", None), ("l", b"sub"), ("l/\u0301y", b"through link\n")],
        solid=False, modes={"abs": 0o120777, "l": 0o120777}),
    "special-modes.7z": lambda: build(
        [("ok.txt", b"ok\n"), ("pipe", b""), ("locked", None), ("locked/f.txt", b"x\n")],
        modes={"ok.txt": 0o100644, "pipe": 0o010644, "locked": 0o040000,
               "locked/f.txt": 0o100000}),
}

if __name__ == "__main__":
    out = sys.argv[1] if len(sys.argv) > 1 else "."
    os.makedirs(out, exist_ok=True)
    for name, make in FIXTURES.items():
        with open(os.path.join(out, name), "wb") as f:
            f.write(make())
