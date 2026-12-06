# RAR extraction fixtures

Real-world RAR archives spanning the format generations ModernPAR must
extract (ROADMAP Phase 4): RAR 1.5 / 2.02 / 3.x / 5.x, old-style (`.rNN`) and
new-style (`.partNN.rar`) multi-volume sets, password-protected data
(`-psw`), encrypted headers (`-hpsw`), solid archives, subdirectories, and
Unicode filenames.

## Provenance

All `*.rar` / `*.r00` / `*.r01` archives (except the three synthesized ones
below) come from the test corpus of the `rarfile` Python library by
Marko Kreen, pinned to commit `db1df339574e76dafb8457e848a09c3c074b03a0`:

  https://github.com/markokr/rarfile/tree/db1df339574e76dafb8457e848a09c3c074b03a0/test/files

License: ISC (see the rarfile repository's LICENSE). Redistribution of these
test files with this notice is permitted.

Every archive's matching `*.exp` file is rarfile's `dumparc` dump of the
expected entry metadata (names, sizes, CRC32, mtimes) — the ground truth the
ArchiveKit tests assert against. The password for every protected archive in
the corpus is `password`.

## Synthesized hostile fixtures (created here, 2026-06-11)

- `corrupt-data.rar` — `rar5-crc.rar` with 16 bytes XOR-flipped at offset
  1000 (inside packed data): headers list fine, extraction must fail the CRC
  check (bad data), not crash.
- `truncated.rar` — first 1200 bytes of `rar5-crc.rar`: archive cut mid-data.
- `not-a-rar.rar` — plain text with no RAR signature: must be rejected as not
  an archive.

Added after the Phase 4 adversarial review (regressions for confirmed findings):

- `corrupt-middle.rar` — `rar5-subdirs.rar` with bytes 144–151 XOR-flipped:
  the SECOND of four files is damaged; the two intact files AFTER it must
  still extract (the unrar.dll sticky-error bug aborted the loop there).
- `corrupt-encrypted.rar` — `rar5-psw.rar` with 16 bytes XOR-flipped at
  offset 1024 (inside encrypted stored data): with the CORRECT password this
  is data damage and must NOT be diagnosed as a wrong password (RAR5 has a
  password check value).
- `corrupt-header3.rar` — `rar3-comment-plain.rar` with one byte of
  file1.txt's header name flipped: genuine RAR 1.5–4.x header corruption must
  surface as damaged data (vendor patch 1 must not mask it).
- `truncated-header.rar` — first 240 bytes of `rar5-crc.rar` (cut inside the
  second file's header): must be reported as damage, never as a clean
  end-of-archive (vendor patch 2 regression).

`rar5-symlink-unix.rar` (from the rarfile corpus, same pin) regression-tests
the warning-skip path: its `random_link` entry targets `../random123`, which
the engine refuses as unsafe — the skip must not fail the whole extraction.

## From the libarchive test corpus (BSD-2-Clause)

`rar3-partly-encrypted.rar` is `test_read_format_rar_encryption_partially.rar`
from libarchive v3.7.4 (`libarchive/test/test_read_format_rar_encryption_partially.rar.uu`,
uudecoded; SHA-256 `144ab2270d4f28a61a857d5ae6248e90ab3be5ed46dc2fc59f9c0a98c7f49407`):
https://github.com/libarchive/libarchive/tree/v3.7.4/libarchive/test

A RAR 3.x archive with an unencrypted header and two 16-byte files:
`foo.txt` with encrypted data first, then `bar.txt` unencrypted. With a wrong
password UnRAR fails `foo.txt` and still unpacks `bar.txt`; the run must place
nothing, so neither may read as extracted. It is not from the rarfile corpus,
so it has no `.exp` file, and its password is `12345678`, not `password`.

## Hand-built with `make-handbuilt-rar5.py` (Python 3 standard library)

No RAR-writing tool is needed (or allowed in CI): `python3 -I
make-handbuilt-rar5.py <folder>` writes these from RARLAB's published RAR 5.0
format description, every entry stored (deterministic; re-running gives
identical bytes). The names are bytes in the file, so twins a Mac disk cannot
hold side by side need no case-sensitive volume to make. `bsdtar -tvf` lists
each one as a check.

- `case-twins.rar` — `Readme.txt` / `README.txt`, the two Unicode forms of
  `café.txt`, a file `notes` then a folder `NOTES/` holding `inner.txt`, a
  file `logs` then `LOGS/a.txt` with the `LOGS/` folder entry after it,
  `Docs/x.txt` then a file `docs`, and `a.txt` / `A.txt` beside a real
  `A 2.txt`. Every entry must reach the disk, the later twin under a number.
- `long-name.rar` — `first.txt`, a file whose name is 300 bytes (more than
  a Mac file name may be), `last.txt`: only the long one fails.
- `link-twins.rar` — `target.txt`, a file `same`, a symlink `SAME`, and two
  symlinks both called `link` (all pointing at `target.txt`).
- `dot-links.rar` — `target.txt`, a folder `d/`, symlinks named `.`, `d/..`
  and `d/.`, then `after.txt`: `.` and `d/..` name no place of their own and
  must read as skipped, not extracted; `d/.` is the folder `d`, so that link
  is saved beside it as `d 2`.
- `locked-folder.rar` — `locked/f.txt` with no permissions, then the folder
  entry `locked/` with none, then `b.txt`: the output must still open.
- `dot-names.rar` — names with `.` or empty parts inside (`a/./b` after
  `a/b`, `DIR/./X` after `dir/x`, `e//f` after `e/f`, a symlink `s/./t` after
  the file `s/t`), and `x/./y 2` before the twins `x/y` / `x/Y`: each must
  land in a place of its own, never on an earlier entry.
- `link-to-twin.rar` — `Readme.txt` / `README.txt`, then a hard link, a file
  copy and a symlink to `README.txt` and the same three to `Readme.txt`.
- `special-modes.rar` — files with set-user-ID and set-group-ID modes, and a
  sticky folder.
- `link-paths.rar` — a symlink `lnk` to `.`, then `lnk/f.txt` and
  `after.txt`: nothing may be written through the link, and a link to the
  top of the output is not made.
- `link-chain.rar` — symlinks `dir/lnk1` → `..` and `dir/lnk1/lnk2` → `..`,
  then `dir/lnk1/lnk2/poc.txt`: nothing may land outside the output.
- `dir-link-escape.rar` — symlinks `d/e/f/l1` → `../../..` and `d/l2` →
  `e/f/l1/..`, the second also marked as a folder, then
  `d/l2/victim.txt` and `after.txt`: the file would land beside the
  archive. `rar3-dir-link-escape.rar` is the same in RAR 1.5–4.x form
  (symlinks whose folder bits are set too, the target in their data).
- `dir-link-inside.rar` — `sub/x`, a symlink `a` → `sub` marked as a
  folder, then `a/x`: it would land on `sub/x`.
- `link-backslash.rar` — `d/a.txt`, `d/A.txt`, then a hard link, a file
  copy, a Windows symlink (also in its absolute `\??\` form) and a junction
  to `d\A.txt`, and a hard link to `d\a.txt`: UnRAR reads `\` as `/`.
- `twin-folders.rar` — `Dir/a.txt` and `dir/a.txt`, and the two Unicode
  forms of `café/b.txt`, with links naming the second of each; and a hard
  link to `Dir/a.txt`.
- `link-through-link.rar` — `t/a.txt`, `t/A.txt`, a symlink `s` → `t`, then
  a hard link, a file copy and a symlink to `s/A.txt`.
- `link-escape-target.rar` — the chain of `dir-link-escape.rar` without
  the folder mark, then a hard link and a file copy to `d/l2/somefile`,
  which would be a file beside the archive.
- `link-nul.rar` — `x`, `y` (mode 0600), then a hard link `hard`, a file copy
  `copy` and a symlink `soft`, each with the stored target `x`, an overlong
  NUL (`C0 80`), `/../y`: UnRAR reads the NUL into the target and goes on to
  `y`, while its library hands over only `x`. None of the three may be made.
- `link-through-top.rar` — one top-level folder `d`: `d/x`, symlinks
  `d/sub/l` → `../../d/x` and `d/m` → `../d/x`, which climb to the top of the
  output and come back down into `d`, and `d/sub/ok` → `../x`. Placed as
  `d 2` beside a user's own `d`, the first two would lead into the user's
  folder; only `ok` may be made.
- `combining-slash.rar` — `t.txt`, then `d/<U+0301>x`, `d/./<U+0301>x` (one
  place on disk) and a symlink `d/<U+0301>l` → `t.txt`: a `/` followed by a
  combining mark still divides the name, so the twins are kept apart and the
  symlink is read from `d`, where there is no `t.txt`.
- `rar3-combining-link.rar` — RAR 1.5–4.x: a symlink `d/k1` → `..`, a symlink
  `d/<U+0301>v` → `k1/../victim`, then a folder `d/./<U+0301>v` with mode 0000,
  and `after.txt`. The folder is the second link's name, so making it would
  change the mode and times of `victim` beside the archive.
  `rar3-combining-link-open.rar` is the same with folder mode 0777.
- `unusable-names.rar` — `q_.txt`, then names a Windows disk refuses
  (`q?.txt`, `c:d.txt`, `dq".txt`, a control character, a trailing dot or
  space, and folders `fold?/` and `fold./`): on a disk that may refuse them
  they are written with `_`, never over `q_.txt`.
- `retry-name.rar` — `lock_ed/f.txt`, then a folder `lock?ed/` nobody may
  open, stored before its file `lock?ed/f.txt`, then `z.txt`: the locked
  file cannot be created, and must not be written as `lock_ed/f.txt` (over
  the first entry) instead.
- `deep-name.rar` — `first.txt`, two files 1,206 characters deep (folders
  of 200 characters) that differ only in their last part, then `last.txt`:
  UnRAR's library hands over 1,023 characters of a name, so both arrive cut
  short and the same; neither may be written under the cut name.

The script also writes `rar3-partly-encrypted-long-name.rar`:
`rar3-partly-encrypted.rar` (below) with one more stored entry, named with
300 bytes, before its end-of-archive block — a wrong password and a name the
disk refuses in one run. Its password is `12345678`.
