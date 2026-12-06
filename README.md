# ModernPAR

A modern, **native arm64** macOS app for PAR2/PAR1 verification, repair, and creation, plus
RAR/zip/7z extraction — a free, open successor to **MacPAR deLuxe** (which is Intel-only and will stop working
when Apple retires Rosetta 2).

Built with **Swift 6 + SwiftUI** (Xcode 26, macOS 14+).

> Status: **Phases 0–9 complete — fully native, no Rosetta anywhere; v2.0.0 shipped.**
> Verify/repair/create for both PAR2 (embedded par2cmdline-turbo) and PAR1
> (pure-Swift GF(2⁸) Reed-Solomon, byte-identical to the original's Intel helper and
> cross-verified by it), RAR, zip and 7z extraction including `.001` splits and SFX, SFV and MD5
> checking, Finder services, completion notifications, VoiceOver, the full six-tab
> preference surface, the post-process rule editor, and in-app help. Every Mach-O in the bundle
> is arm64-only (CI-gated, including the embedded Sparkle 2). 1,207 tests, including byte-for-byte
> oracle checks against the original tools and license-compliance gates. The signing /
> notarization / Sparkle / DMG pipeline is live: **v2.0.0 is the latest release** — a
> notarized, stapled DMG (Gatekeeper-accepted offline, app and DMG both stapled) with an
> EdDSA-signed Sparkle appcast served from GitHub Releases, and in-app auto-updates are
> verified working end-to-end (each release's "What's New" notes show in the updater).
> Tagged releases build, sign, notarize, and publish entirely in CI. See [docs/ROADMAP.md](docs/ROADMAP.md) and the
> [releases page](https://github.com/smandable/ModernPAR/releases).

## What it does

- **Verify & repair** PAR2 and PAR1 sets — drop a `.par2` (or its folder) and it auto-verifies,
  then auto-repairs damage, with per-file status and "need N more recovery blocks" math.
- **Extract** RAR (2/3/5, multi-volume, password-protected, encrypted-header), zip
  (ZipCrypto + WinZip AES) and 7z archives (including split `.7z.001` sets; encrypted 7z is
  not supported) — `Cmd-U`, drag-drop, or open-with.
- **Check SFV and MD5 checksum files** — verify only; they carry no recovery data.
- **Auto post-process**: a successful verify/repair chains straight into extracting the set's
  `.rar`/`.zip`/`.7z` payload — the hands-off SABnzbd/NZBGet pipeline, in one window.
- **Create** PAR2 recovery sets: add files or a whole folder tree, pick redundancy %, block size
  (automatic or manual), and recovery-file count and sizing, then Create Set (`⌘↩`) — the index
  and recovery volumes land in the folder and verify clean in `par2cmdline`/MultiPar.
- **Open a folder** to check every PAR set inside it, subfolders included; File ▸ Open Recent
  reopens the last ten.
- **Finder integration**: right-click files in Finder ▸ Services to verify, extract, or start
  a new PAR2 set.
- **A file list you can work in**: sort by status, name, size or blocks needed; right-click
  for Show in Finder, Quick Look and Copy Name; every status readable by VoiceOver.
- **CPU-core limit** for long PAR2 repairs and creates (Settings ▸ Other).
- Drag-and-drop, dock-open, a notification with "Show in Finder" when a run finishes, and a
  one-time per-folder access grant that the sandbox needs (remembered across launches).

See [docs/PRD.md](docs/PRD.md) for the full prioritized feature list and non-goals.

## Architecture at a glance

- **PAR2 engine** = [par2cmdline-turbo](https://github.com/animetosho/par2cmdline-turbo)
  (GPL-2.0-or-later), **embedded in-process** as a C++ SwiftPM target behind an exception-catching
  `extern "C"` shim (Swift consumes it as a plain C module — no C++ interop leaks out). Legal
  because ModernPAR is itself GPL-2.0-or-later. A bundled-CLI subprocess engine
  (`HelperProcessEngine`) sits behind the same protocol as the designed-in fallback. Distribution
  is Developer-ID / notarized, **not** the Mac App Store (GPLv2 §6 vs Apple's Store terms — see
  [docs/research/08](docs/research/08-mas-and-engine-alternatives.md)).
- **PAR1** and the **read-only PAR parser** are **pure Swift** (no Intel binary, no GPL).
- **RAR** = RARLAB UnRAR 7.2.4 (extraction-only) in `CUnrar`, behind an `extern "C"` shim; **zip**
  and **7z** = the system **libarchive** via `CLibArchive` (vendored headers + the SDK link stub). Both are
  consumed as plain C modules, so — unusually — **no target in the project uses C++ interop**.
  UnRAR is GPL-incompatible (field-of-use restricted) and kept in its own separately-licensed
  component, never merged into the GPL engine's link unit.
- UI = `WindowGroup(for: SessionRoute)` (not `DocumentGroup` — a "document" here is a long-running,
  folder-scoped session). Concurrency = per-engine serial queues + `AsyncStream<EngineEvent>` +
  a coalesced `@MainActor` model; every engine (verify/repair, RAR, zip, create) streams the same
  event type, so one window renders them all.

Full detail and the reasoning (with multi-agent adversarial verification of the risky calls) live
in [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) and [docs/research/](docs/research/).

## Layout

```
App/                  Xcode app target (thin SwiftUI shell): @main App, AppDelegate, Info.plist, entitlements
Packages/PARKit/      Local SwiftPM package — the engine + logic layer
  ModernPARCore/        models, status state machine, engine protocols, post-process rules, bookmarks (C/C++-free)
  Par2Kit/              PAR2 engines: EmbeddedEngine (verify/repair/create) + HelperProcessEngine fallback
  Par2Cxx/              vendored par2cmdline-turbo + the extern-C par2 shim
  ArchiveKit/           RARExtractor (CUnrar) + zip and 7z extractors (CLibArchive) + shared placement
  CUnrar/               vendored RARLAB UnRAR 7.2.4 + the extern-C unrar shim
  CLibArchive/          vendored libarchive headers + system-library link
  ModernPARUI/          SwiftUI views, scenes, menu commands
ModernPAR.xcodeproj/  app project (links PARKit statically)
docs/                 PRD, ARCHITECTURE, ROADMAP, SCAFFOLD, and research/ (00–08)
```

## FAQ

**Why does ModernPAR ask for access to a folder?** ModernPAR runs in the macOS App
Sandbox, so it can read and write only the folders you hand it. Opening a single `.par2` or `.rar` grants that one file, but a set needs
its whole folder to read the other volumes and write the repaired or extracted output. The
first time you open something in a folder, a panel pre-selected to that folder asks you to
grant access. The grant is remembered across launches, and granting a parent folder covers
everything inside it. Full Disk Access and Finder permissions do not apply to a sandboxed
app. If a window says "Folder access needed", click **Grant Folder Access…** in the window
or in the File menu.

**What is the lock on the "Built-in Unrar" rule?** It marks the rule as part of the app: it
always runs last, after your own rules, and cannot be edited or removed. It is not disabled.

## Build & run

```bash
# Unit tests (headless — about a minute, 1,200+ tests)
swift test --package-path Packages/PARKit

# Build + run the app
xcodebuild -project ModernPAR.xcodeproj -scheme ModernPAR -configuration Debug -derivedDataPath build build
open build/Build/Products/Debug/ModernPAR.app

# Lint
swift format lint --strict --recursive App Packages/PARKit/Sources
```

Requires Xcode 26+ (Swift 6) on Apple Silicon.

## Licensing

**ModernPAR is free software, licensed under the GNU GPL version 2 or (at your option) any later
version** — see [COPYING](COPYING). This is what permits embedding the GPL par2cmdline-turbo
engine in-process. The bundle also contains the field-of-use-restricted RARLAB UnRAR source,
which is GPL-incompatible and therefore kept in its own separately-licensed component
(extraction-only); zip extraction links the system libarchive (BSD). See
[THIRD-PARTY-LICENSES.md](THIRD-PARTY-LICENSES.md). **A legal review is required before any public
release** — primarily for the GPL + UnRAR coexistence.
