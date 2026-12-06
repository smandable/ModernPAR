# Zip extraction fixtures

Coverage for the Phase 5 `ZipExtractor` (system libarchive): plain/stored/
deflate zips, nested + unicode names, single-top-level placement, both zip
encryption schemes, and hostile inputs.

## Built locally (2026-06-11, macOS `/usr/bin/zip` + `python3 zipfile`)

- `plain.zip` — `file1.txt` (20 B) + `file2.txt` (84 B), deflate; two
  top-level items → wrapper-folder placement.
- `subdirs.zip` — single top-level `sub/` containing `dir with space/
  nested.txt` and `üñïçødé/файл.txt` → direct placement, no wrapper.
- `stored.zip` — `file1.txt`, method=store.
- `zipcrypto.zip` — `secret.txt` (15 B) + `file1.txt`, traditional PKZIP
  (ZipCrypto) encryption, password `password`.
- `traversal.zip` — crafted: `good.txt` plus entries named `../escape.txt`
  and `nested/../../escape2.txt`; extraction must deliver `good.txt` and
  refuse to write outside the staging root.
- `absolute.zip` — crafted: an entry named `/tmp/abs-escape.txt` plus
  `ok.txt`; the absolute path must not be honored.
- `truncated.zip` — first 130 bytes of `plain.zip` (cut inside the second
  entry's local data; a central-directory-only cut is invisible to a
  streaming reader). `file1.txt` is complete and is still delivered.
- `not-a-zip.zip` — plain text, no zip signature.

## Added after the Phase 5 adversarial review (regressions for confirmed findings)

- `streaming-unset-size.zip` — data-descriptor (bit-3) entries written to an
  unseekable stream, then the EOCD signature corrupted so libarchive uses its
  STREAMING reader (sizes unset at header time). Must extract the real bytes,
  not write 0-byte files and report success.
- `lying-size.zip` — STORED `liar.txt` whose declared uncompressed size (10)
  is smaller than its real data (40 bytes) → `archive_write_data_block`
  returns ARCHIVE_WARN. Must be a per-file failure, not a whole-run abort;
  `honest.txt` after it must still extract.
- `symlinks.zip` — `good.txt` plus an absolute symlink (`abs_link →
  /etc/passwd`) and an escaping symlink (`escape_link → ../../../../tmp/evil`);
  both unsafe links must be skipped (like the RAR engine), `good.txt`
  extracted, run successful.
- `staging-name.zip` — a single entry under `.ModernPAR-extract-evil/`; the
  staging-prefix top-level component must be refused so it cannot be reaped by
  a later run's stale-staging sweep.

## Added for undelivered-output rows (2026-12-05, macOS `/usr/bin/zip`)

- `mixed.zip` — `open.txt` (29 B, deflate, NOT encrypted) followed by
  `secret.txt` (31 B, stored, ZipCrypto, password `password`): with a wrong
  password the first entry unpacks before the second fails, and nothing may
  read as extracted afterwards.

## Twin names (2026-12-05)

`case-twins.zip` — made with `/usr/bin/bsdtar` (libarchive 3.7.4) from a tree whose files have
distinct names, renamed with `-s` because a Mac disk cannot hold the twins
side by side (`$NFC` / `$NFD` are `café.txt` in each Unicode form):

```
LC_ALL=en_US.UTF-8 bsdtar --format zip -cf case-twins.zip \
  -s ',^r1.txt$,Readme.txt,' -s ',^r2.txt$,README.txt,' \
  -s ",^c1.txt\$,$NFC," -s ",^c2.txt\$,$NFD," -s ',^n$,notes,' \
  -s ',^d$,NOTES,' -s ',^d/,NOTES/,' -s ',^k2$,docs,' \
  -s ',^k$,Docs,' -s ',^k/,Docs/,' r1.txt r2.txt c1.txt c2.txt n d k k2
```

Contents: `Readme.txt` ("first readme"), `README.txt` ("second readme"), the
two café.txt ("nfc", "nfd"), a file `notes`, a folder `NOTES/` holding
`inner.txt`, a folder `Docs/` holding `x.txt`, and a file `docs`. Names the
disk treats as one must not replace each other in staging.

`rename-clash.zip` — a twin's new name must not be one a later entry uses:

```
LC_ALL=en_US.UTF-8 bsdtar --format zip -cf rename-clash.zip \
  -s ',^a1$,a.txt,' -s ',^a2$,A.txt,' -s ',^a3$,A 2.txt,' \
  -s ',^b1$,b.txt,' -s ',^b2$,B.txt,' -s ',^f$,B 2.txt,' -s ',^f/,B 2.txt/,' \
  a1 a2 a3 b1 b2 f
```

`a.txt` ("a lower"), `A.txt` ("A upper"), a real `A 2.txt` ("real A 2"),
`b.txt` ("b lower"), `B.txt` ("B upper") and a real folder `B 2.txt/`
holding `inner.txt`: the twins become `A 3.txt` and `B 3.txt`.

## Hand-built with `make-handbuilt-zip.py` (Python 3 standard library)

`python3 -I make-handbuilt-zip.py <folder>` writes this (deterministic; stored
entries made "on Unix", so each carries its Unix mode):

- `combining-slash.zip` — `ok.txt`, `../<U+0301>x`, a symlink `abs` →
  `/<U+0301>x`, a folder `sub/`, a symlink `l` → `sub`, then `l/<U+0301>y`. A
  `/` followed by a combining mark is still a `/`: the second entry climbs out,
  the link is absolute, and the last entry leads through `l`.

## From the libarchive test corpus (BSD-2-Clause)

`aes128.zip` / `aes256.zip` are `test_read_format_zip_winzip_aes{128,256}.zip`
from libarchive v3.7.4 (`libarchive/test/*.uu`, uudecoded; password
`password`, single `README` entry of 6818 bytes):
https://github.com/libarchive/libarchive/tree/v3.7.4/libarchive/test
