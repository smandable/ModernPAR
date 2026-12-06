# 7z extraction fixtures

Coverage for `SevenZipExtractor` (system libarchive, through the engine it
shares with `ZipExtractor`): every codec bsdtar can write, branch filters,
solid and non-solid layouts, splits, encrypted archives (refused), hostile
names and damaged headers. Nothing here needs a tool that is not part of
macOS, apart from Python 3 for the hand-built set.

## Made with `/usr/bin/bsdtar` (bsdtar 3.5.3, libarchive 3.7.4; 2026-12-05)

The tree for the codec fixtures:

```
a.txt                       9 B   "hello 7z\n"
empty.bin                   0 B
emptydir/
sub/rand.bin           20 000 B   random (Python random.Random(42))
sub/deeper/text.txt    49 890 B   "line N of some repetitive text\n", N = 0…1499
Ünïcødé — 日本語.txt        13 B   "unicode name\n"
```

made with `xattr -cr tree`, then from inside it, once per codec:

```
bsdtar --format 7zip --options 7zip:compression=<codec> -cf ../<codec>.7z .
```

- `lzma1.7z`, `lzma2.7z`, `bzip2.7z`, `deflate.7z`, `ppmd.7z`, `copy.7z` —
  one per codec. bsdtar always writes a single solid folder, so these are
  also the solid fixtures. Each carries a `./` root entry (skipped quietly).
- `truncated.7z` — the first 10 000 bytes of `lzma2.7z` (`head -c 10000`).
- `split.7z.001` … `split.7z.003` — the same tree with
  `compression=copy`, cut with `split -b 30000 -a 3` and renamed to
  `.001`–`.003` (7-Zip's "split to volumes" naming).
- `single.7z` — one top-level file, `single.txt` ("just one file\n"):
  placed directly, without a wrapper folder.
- `hostile.7z` — from a folder holding `ok.txt`, `p.txt`, `t1.txt`,
  `t2.txt`, `st.txt` and three symlinks (`safe-link → ok.txt`,
  `escape-link → ../../outside`, `abs-link → /etc/passwd`):

  ```
  bsdtar --format 7zip -P -cf hostile.7z \
    -s ',^p.txt$,../../escape.txt,S' -s ',^t1.txt$,dup.txt,S' \
    -s ',^t2.txt$,dup.txt,S' -s ',^st.txt$,.ModernPAR-extract-evil/st.txt,S' \
    ok.txt p.txt t1.txt t2.txt st.txt safe-link escape-link abs-link
  ```

  A traversal name, a duplicate name (the second `dup.txt` holds "twin two"),
  a staging-prefix name and two unsafe links next to a safe one.
- `absolute.7z` — `ok.txt` plus `abs.txt` stored as `/tmp/abs-escape.txt`
  (`-P -s ',^abs.txt$,/tmp/abs-escape.txt,S'`): re-rooted into the output,
  never written to `/tmp`.
- `not-a-7z.7z` — plain text with a `.7z` name.

## Twin names (2026-12-05)

`case-twins.7z` — made with `/usr/bin/bsdtar` (libarchive 3.7.4) from a tree whose files have
distinct names, renamed with `-s` because a Mac disk cannot hold the twins
side by side (`$NFC` / `$NFD` are `café.txt` in each Unicode form):

```
LC_ALL=en_US.UTF-8 bsdtar --format 7zip -cf case-twins.7z \
  -s ',^r1.txt$,Readme.txt,' -s ',^r2.txt$,README.txt,' \
  -s ",^c1.txt\$,$NFC," -s ",^c2.txt\$,$NFD," -s ',^n$,notes,' \
  -s ',^d$,NOTES,' -s ',^d/,NOTES/,' -s ',^k2$,docs,' \
  -s ',^k$,Docs,' -s ',^k/,Docs/,' r1.txt r2.txt c1.txt c2.txt n d k k2
```

Contents: `Readme.txt` ("first readme"), `README.txt` ("second readme"), the
two café.txt ("nfc", "nfd"), a file `notes`, a folder `NOTES/` holding
`inner.txt`, a folder `Docs/` holding `x.txt`, and a file `docs`. Names the
disk treats as one must not replace each other in staging.

`rename-clash.7z` — a twin's new name must not be one a later entry uses:

```
LC_ALL=en_US.UTF-8 bsdtar --format 7zip -cf rename-clash.7z \
  -s ',^a1$,a.txt,' -s ',^a2$,A.txt,' -s ',^a3$,A 2.txt,' \
  -s ',^b1$,b.txt,' -s ',^b2$,B.txt,' -s ',^f$,B 2.txt,' -s ',^f/,B 2.txt/,' \
  a1 a2 a3 b1 b2 f
```

`a.txt` ("a lower"), `A.txt` ("A upper"), a real `A 2.txt` ("real A 2"),
`b.txt` ("b lower"), `B.txt` ("B upper") and a real folder `B 2.txt/`
holding `inner.txt`: the twins become `A 3.txt` and `B 3.txt`.

## Hand-built with `make-handbuilt-7z.py` (Python 3 standard library)

bsdtar cannot write filters, non-solid archives or 7z encryption, so
`python3 -I make-handbuilt-7z.py <folder>` writes these (deterministic;
re-running gives identical bytes). The shared entry list is `dir/`,
`dir/code.bin` (40 384 B with x86 call and ARM branch opcodes, SHA-256
`c56395b8…`), `dir/notes.txt` (850 B) and an empty `empty.txt`.

- `bcj-x86.7z`, `bcj-arm.7z` — LZMA2 behind the x86 BCJ / ARM branch filter.
- `nonsolid.7z` — one folder per file.
- `aes-data.7z` — file data in a folder that declares 7-Zip's AES-256 coder
  (filler bytes, no real encryption: enough to test the refusal).
- `aes-header.7z` — the header itself behind the AES coder.
- `aes-partial.7z` — non-solid; `dir/code.bin` plain, `dir/notes.txt` in an
  AES folder. Nothing may be extracted, the plain file included.
- `unsupported-method.7z` — LZMA2 plus the RISC-V filter ID (`0x0B`), which
  libarchive 3.7.4 does not implement: "unsupported", never "damaged".
- `unsupported-header.7z` — the header itself packed with LZMA2 plus the
  RISC-V filter: refused as unsupported while listing, before any entry.
- `damaged-second-folder.7z`, `unsupported-second-folder.7z` — not solid:
  `first.txt` is fine, `second.txt`'s folder has overwritten packed data (or
  the RISC-V filter), `third.txt` is never reached. `first.txt` is still
  delivered and the run fails.
- `bad-utf16.7z` — `ok.txt`, a name holding a lone UTF-16 surrogate, and
  `after.txt`: the bad name is skipped and reported, the rest extract.
- `unnamed-collision.7z` — a real file called `entry 2`, then an unreadable
  name as the second entry, then `after.txt`: the skip must not touch the
  real file's row.
- `huge-count.7z` — a header claiming 99 999 999 files for two entries.
- `special-modes.7z` — Unix modes stored as p7zip does: `ok.txt`, a named
  pipe `pipe`, a folder `locked/` with no permissions holding `locked/f.txt`
  with none. The pipe is skipped; the folder and file come out openable.
- `combining-slash.7z` — `ok.txt`, `../<U+0301>x`, a symlink `abs` →
  `/<U+0301>x`, a folder `sub`, a symlink `l` → `sub`, then `l/<U+0301>y`. A
  `/` followed by a combining mark is still a `/`: the second entry climbs out,
  the link is absolute, and the last entry leads through `l`.

## From the libarchive test corpus (BSD-2-Clause)

Real 7-Zip-made archives that macOS tools cannot make. Each is a file from
libarchive's own test suite at tag `v3.7.4`, licensed BSD-2-Clause (the
default licence in libarchive's `COPYING`). Each was downloaded on 2026-12-05
into its own empty folder from
`https://raw.githubusercontent.com/libarchive/libarchive/v3.7.4/libarchive/test/<name>.uu`,
uudecoded (`uudecode -o <name> <name>.uu`) and renamed:

- `libarchive-encryption-data.7z` — `test_read_format_7zip_encryption.7z`:
  `bar.txt` (4 B) in AES-256, password `password`.
  SHA-256 `91f5427859ad1391c9fb877c98e4b55213c479f39fd012882f7d112388842076`.
- `libarchive-encryption-header.7z` —
  `test_read_format_7zip_encryption_header.7z`: the header itself encrypted.
  SHA-256 `6d91af6a1632666d014ea44736074b77a6722c820c8400d14e036f3b6f4538ac`.
- `libarchive-encryption-partially.7z` —
  `test_read_format_7zip_encryption_partially.7z`: `bar_unencrypted.txt`
  plain, `bar_encrypted.txt` in AES-256. Nothing may be extracted.
  SHA-256 `7dfdfacca7d6c77cf1ddb1bf90990d13f181cf3e74b02631d47819875254e592`.
- `libarchive-bcj2-lzma2.7z` — `test_read_format_7zip_bcj2_lzma2_1.7z`: BCJ2
  plus LZMA2 holding `x86exe` (27 328 B, a FreeBSD i386 executable; its
  SHA-256 is `9f240067…` and bsdtar's CRC check agrees).
  SHA-256 `8389624dbe6f2c0be6ca50f45fad07c55c66096dc689840135bbf2ea0b242e71`.

Browse: https://github.com/libarchive/libarchive/tree/v3.7.4/libarchive/test
