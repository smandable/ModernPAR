# Changelog

All notable changes to ModernPAR are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project follows
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Fixed
- The Log line about the CPU core limit named the setting by its old label, "Limit PAR2
  processing"; it now says "Limit the CPU cores PAR2 uses", as Settings ▸ Other does.

## [2.0.0] — 2026-12-06

The biggest update since 1.0: new features, a reworked interface and many safety fixes for
damaged and deliberately crafted files. Your settings and post-processing rules are kept; only
the file list's stored column widths are reset once.

### Highlights
- 7z extraction, including split `.7z.001` sets.
- SFV and MD5 checking, which can go straight on to extraction.
- PAR2 sets that span subfolders, and opening a folder opens every set inside it, subfolders
  included unless you turn that off.
- Finder Services: "Verify or Extract with ModernPAR" and "Create PAR2 Set with ModernPAR".
- A notification when a verify, repair or create finishes.
- A file list you can sort, with Quick Look, Show in Finder and VoiceOver.
- File ▸ Open Recent, an optional CPU-core limit for PAR2, and clearer menus, Settings, status
  line and Log.
- The PAR2 engine is now par2cmdline-turbo 1.5.0.
- Many safety fixes: a crafted PAR2 set or RAR archive can no longer reach files outside its
  folder or the extraction's output, and a PAR2 or PAR1 repair that can't go ahead safely stops
  before it changes anything.

### Added
- Extract 7z archives with ⌘U, by dropping one on a window, from Finder's Open With and the
  "Verify or Extract" service, or automatically after a clean check: LZMA, LZMA2, BZip2,
  Deflate, PPMd and branch filters, solid or not, including `name.7z.001` splits opened from
  any volume. A truncated archive or a missing split volume is reported by name. Encrypted 7z
  archives are not supported; ModernPAR says so and extracts nothing. Two built-in
  post-processing rules for `.7z` and `.7z.001` are added once, after any rules of your own,
  so a rule you already wrote for those files keeps running first.
- Check SFV and MD5 checksum files. Open an `.sfv` or `.md5` any way you open a PAR set and
  each listed file is marked OK, bad checksum or missing. It is a check only: these files
  carry no recovery data. When every file is correct, post-processing runs as after a clean
  PAR verify, so an `.sfv` beside a RAR set can go straight on to extraction. A line of the
  checksum file that can't be read keeps the check from passing. ModernPAR is offered under
  Open With for both types without becoming their default app.
- PAR2 sets can span subfolders. Add a folder, or files from several subfolders, to a New
  PAR2 Set window and each file is stored by its path inside their common folder. Verify and
  repair handle damaged and missing files in subfolders, including a whole missing subfolder.
  A folder added later must share that common folder with the files already listed. PAR1
  sets stay within one folder.
- Opening a folder opens every PAR set in it, and in its subfolders unless "When opening a
  folder, also open the sets in its subfolders" is turned off in Settings ▸ Other. Each
  further set gets its own window, each set opens once however the folders were selected, and
  ModernPAR asks once, in front, before one action opens more than 10 windows. A window
  restored at launch whose set has since gone shows what its folder holds now.
- Finder integration ([#1](https://github.com/smandable/ModernPAR/issues/1)): right-click a
  selection in Finder and choose "Verify or Extract with ModernPAR" (PAR2 and PAR1 files, SFV
  and MD5 files, RAR, zip and 7z archives, folders) or "Create PAR2 Set with ModernPAR" (any
  files) from Services. Verify or extract behaves exactly like opening the items in
  ModernPAR, and selecting every volume of a set opens it once; create opens a New PAR2 Set
  window with the files already added. Turn either command on or off in System Settings ▸
  Keyboard ▸ Keyboard Shortcuts… ▸ Services.
- A notification when a verify, repair or create finishes: all files correct, repaired,
  repair not possible (with how many more recovery blocks the set needs), set created, or
  failed. While ModernPAR is the active app it goes quietly to Notification Center; otherwise
  it shows a banner. Click it, or its Show in Finder button, to reveal the set, or the set's
  folder once its PAR files are in the Trash. A check that goes on to extract an archive
  posts one notification for the whole run, and a canceled run posts none. Turn them off in
  System Settings ▸ Notifications ▸ ModernPAR.
- Sort the file list by clicking a column header. Status puts problem files first, Name keeps
  Finder's number order (`.r2` before `.r10`), and Size and Blocks Needed sort too. Click
  again to reverse.
- Right-click files in a set's list for Show in Finder, Quick Look and Copy Name. Space opens
  Quick Look, a double-click shows the file in Finder, and File ▸ Show in Finder and File ▸
  Quick Look (⌘Y) act on the selection. One action takes up to 100 files; with more
  selected, the menu says so.
- VoiceOver support. Each file's status is spoken and shown as a tooltip, in the words that
  fit the window: a recovery set's files as OK, damaged or missing, an archive's entries as
  extracted, skipped or failed. The outcome of every run is announced, along with a declined
  folder grant and a set that can't be opened, and the toolbar, banners, New Set windows and
  post-processing rule list are labelled.
- File ▸ Open Recent lists the last ten things opened, with Clear Menu. An item that can no
  longer be found says so and leaves the list.
- Settings ▸ Other ▸ "Limit the CPU cores PAR2 uses" (off by default) caps the cores a PAR2
  repair or create uses to compute recovery data, which keeps the Mac responsive during a
  long run. File reading runs alongside, so a run can use a little more; at 1, a verify also
  reads one file at a time. It applies to the next run that starts, without relaunching.
  PAR1 sets always use a single core.
- The New PAR2 Set window can set how many recovery files to create, as par2's `-n` does
  ([#2](https://github.com/smandable/ModernPAR/issues/2)). Leave it on Automatic, or choose
  any number up to the set's recovery block count. A chosen number shares the recovery data
  out evenly between the files.
- The New PAR2 Set window previews the recovery files before you create them: how many, their
  size range and total, the blocks in each, and the size of the index file. It updates as you
  change the settings or the file list.

### Changed
- The PAR2 engine is now par2cmdline-turbo 1.5.0. Sets made by earlier versions verify and
  repair exactly as before, and repairs are byte-identical.
- "Move PAR files to the Trash after a successful repair or extraction" (Settings ▸ Basic, off
  by default) now also clears a set's PAR files after an extraction, as MacPAR deLuxe did
  ([#3](https://github.com/smandable/ModernPAR/issues/3)). They go to the Trash once a
  damaged set is repaired, or once a set whose files are all correct (or were repaired) has
  its whole archive extracted from the set's window; a partial extraction keeps them, and so
  does a set that only verifies clean. It now takes the set's recovery volumes too, not just
  the file that was opened, and works for PAR1 sets (.par/.pNN).
- The menus use today's names: File ▸ New PAR2 Set, New PAR1 Set, Open…, Extract Archive…;
  Operation ▸ Verify and Repair, Verify Only, Create Set, Cancel Operation, Run
  Post-Processing; Edit ▸ Select Files with Problems. Creating a set is now Operation ▸
  Create Set (⌘↩), and ⇧⌘S is only File ▸ New PAR2 Set; it used to start a create in a New
  Set window, or open another window, depending on whether Create was available. The other
  keyboard shortcuts are unchanged.
- Operation ▸ Extract extracts the open archive again, and Operation ▸ Add Files… (⇧⌘A) adds
  files in a New Set window, so neither needs the toolbar.
- File ▸ Open…, Open Recent, Extract Archive…, New PAR2 Set and New PAR1 Set use the front
  window when it is still empty, instead of leaving it behind. The empty window says what it
  accepts ("Open or drop a PAR2 or PAR1 file, an SFV or MD5 file, an archive, or a folder.")
  and has an Open… button.
- Operation ▸ Verify Only is a check with no side effects: it never goes on to
  post-processing, and it stays Verify Only after a folder-access prompt.
- A set opens in one window. Opening several files of one set, or a set a window is still
  opening, checking, repairing or extracting, from Finder, the Dock, a drop or Services,
  brings that window forward instead of opening a second one. Dropping several items on a
  window opens each set once: the first in that window when it is free, the others in windows
  of their own, with one question before many windows open.
- Each set window is titled with what it has open: the file's name, the folder's name for a
  folder open, or the archive's name. The Window menu, tabs and Mission Control can tell
  several sets apart, and the title bar has the document's icon and path menu.
- The toolbar names each window's main action beside its icon (Verify, Repair, Extract,
  Create), and both toolbars can be customized, including Icon and Text.
- The output pane is now called the Log. It opens at its own height under a divider that can
  be dragged, the file list takes the rest of the window, and it starts at and follows its
  newest line, so a run's outcome is in view. View ▸ Show Log / Hide Log shows and hides it,
  and a New Set window grows to make room for it.
- The status line uses the notifications' words: "All files are correct.", "Repairing
  files…", "Repair complete.", "Repair not possible: 3 more recovery blocks needed.", "Only
  files without recovery data are missing." A New Set window with files added reads "Ready to
  create.", and an internal error says to look in the Log. Sets are "repaired", not
  "restored", everywhere.
- The status line marks success with a green check mark, a failure with a red octagon and a
  possible repair with a yellow triangle, and its text stays in the normal text colour (green
  text on the light status bar was hard to read). It shows a running percentage ("Verifying
  the files… 42%"). An empty window's status line is blank, a queued window says "Waiting for
  another window to finish…", and a restored window "Not verified yet. Click Verify to check
  the files.", where all three used to say "Waiting to start".
- The file list gives its width to Name: Size and Blocks Needed stay narrow, a name too long
  for the column loses its middle rather than its end (where Usenet names differ), and its
  tooltip shows it whole. Column widths stored by an earlier version are reset once; column
  order and hidden columns are kept.
- The set header groups its counts ("2,002 source"), shows fewer facts when the window is too
  narrow for all of them, and shows the whole line as a tooltip. Large counts are grouped in
  the status line and notifications too ("1,287 more recovery blocks needed").
- The recoverable-file triangle carries a black exclamation mark, so it stands out on white
  rows.
- The New PAR2 Set window shows every option and the set summary at its default size, with the
  summary in view below the options and the Log once a run has produced output. Both New Set
  windows cut long names in the middle with the full name as a tooltip, show no error before
  any file is added, put the redundancy percentage at the right beside its stepper, and call
  PAR1 recovery files "recovery files" rather than "Pnn".
- Settings tabs read Basic, PAR1, PAR2, Extraction, Post-Processing and Other, and the window
  is as tall as the tab it shows. The "Unrar" tab is now "Extraction", since it governs zip
  and 7z extraction too, with the headings Destination and After a Successful Extraction; its
  destination choice is labelled "Extract files:", and the segments choice and the legacy
  file name encoding say they apply to RAR archives. The Basic tab's first row is "New
  windows: Verify and repair / Create a set", the PAR1 tab speaks of recovery files rather
  than Pnn files, every on/off row is a switch (the CPU core limit has its number on a row of
  its own), and the PAR2 tab no longer repeats "Block size" in a heading and a label. No
  setting changes.
- The post-processing rule list behaves like a Mac list: double-click or Return edits a rule,
  the Delete key deletes it, rules can be dragged into order, and the buttons read Edit… and
  Restore Defaults…. The rule sheet explains the pattern syntax.
- The archive password prompt is titled "Password Required", names the archive with its
  extension, keeps Extract disabled until a password is typed, and labels its field for
  VoiceOver.
- The wrong-checksums warning takes one line in the Log instead of two paragraphs, its
  explanation is easier to read, and a Make a New Set… button opens a New PAR2 Set window.
  A set with the checksum problem from ModernPAR 1.0.1 and earlier is still never repaired,
  however the run is started, and it shows the same warning as when it is opened.
- Log lines say "Loaded the PAR2 set: 3 files." (without the set's id) and "Moved 3 PAR files
  to the Trash.", with real plurals ("2 files", "1 segment") instead of "file(s)", and
  "canceled" is spelled one way throughout.
- Help describes the app as it is: Settings rather than Preferences, a new section on reading
  the file list (status icons, Blocks Needed, sorting, Show in Finder, Quick Look, copying
  names, Select Files with Problems, the Log, Verify and Repair against Verify Only, the
  wrong-checksums warning), block size and recovery files when creating a set, .sfv and .md5
  in the Finder service, Open Recent and the other new menu items, and every keyboard
  shortcut.
- A PAR2 set is refused, before anything is read or written, when its file names lead outside
  its own folder (through symbolic links, `..` parts, or two names that reach one file
  through a symbolic link), or when its recovery files disagree about which files belong to
  it. The window says why. Members that are hard links of each other are fine: a repair
  restores each name as a file of its own.
- A PAR2 verify or repair now reaches every file through the set's own folder and never
  through a link that leads out of it, even if the folder changes while the run is going.
  Sets whose files are linked inside their folder, by any spelling, work as before. A repair
  that cannot go ahead safely (a name the disk cannot hold, or a file in the way that cannot
  be read) stops before any damaged file is moved aside, and says why.
- PAR1 repair now rebuilds every damaged file, reads it back and checks it before it renames
  or moves anything, so a repair that fails or is canceled leaves the folder as it was. If a
  rebuilt file can't be put in place, the damaged original goes back or the rebuilt copy is
  kept beside it; a complete rebuilt copy is never deleted, and the next repair uses it. A
  repair never replaces a file that appears at a name while it works.
- When a PAR1 index file is damaged, ModernPAR takes the file names from the set's intact
  parity volumes, provided they agree, and says so. Otherwise it checks the files but renames
  and rebuilds nothing, and says why.
- Extracting with "Overwrite" never deletes anything: the item being replaced goes to the
  Trash, and if the Trash refuses it both are kept. A folder that holds the archive itself is
  never replaced (before, it could be moved to the Trash); the output is saved under another
  name. If the new output then can't be moved in, the old item is put back.
- Every RAR entry is now written to a place of its own; before, an entry could replace
  another entry, or a file outside the output folder, through names with "." parts,
  backslashes, links or look-alike spellings. Entries whose names differ only in letter case
  or Unicode form are saved side by side as "name 2", as zip entries are, and an entry with
  no safe place is held back and the archive kept. A RAR link (symbolic link, hard link or
  file copy) is made only when it points at exactly one entry of the same archive, and
  nothing is written beneath a link's name.
- Extracted files never keep set-user-ID, set-group-ID or sticky bits, and named pipes and
  device entries in an archive are skipped.
- An extraction that fails after delivering some files now reads "Partly extracted", with how
  many files were extracted, failed, skipped or not reached, and a failed run shows its
  reason beside the status. A failed extraction no longer says all files were extracted.
- Cancel during a create that has already written the whole set keeps the set and says it
  was created, as a late Cancel during an extraction keeps its output.

### Fixed
- The Help window no longer opens every time you double-click a .par2 or .rar in Finder or
  drop one on the Dock icon ([#3](https://github.com/smandable/ModernPAR/issues/3)).
  Launching ModernPAR that way now opens the set itself, instead of only the Help window.
- Canceling a verify of a set with more than one file could hang the app.
- Adding thousands of files to a New PAR2 Set window no longer freezes the app.
- Closing a New Set window just as the set finishes no longer deletes the finished set, and
  closing one mid-create stops the create.
- A post-processing rule now extracts or opens the file the PAR2 set verified. For a set that
  stores a file under two different names, or a folder holding another file of the same
  displayed name, a rule could act on the wrong file.
- An archive's entries no longer stay shown as in progress after a wrong password or a
  canceled password prompt, and no longer read "Extracted" after an extraction that left
  nothing in the folder (a wrong password, a cancel, or a failure before the output was moved
  into place). They read "Not extracted yet", and the Log says nothing was extracted.
- A run that fails before it starts now says so, instead of staying at "Waiting to start".
- Renamed files were not found when the set sat in a folder whose name contains ".par2".
- A repair could put a file the set doesn't protect in place of one it does, and an intact
  file outside the recovery set could be reported missing.
- "Blocks Needed" could show on the wrong file when several files hold runs of empty
  (all-zero) data.
- Malformed `.par2` files are handled more safely: repeated file IDs, empty or conflicting
  file names, sets without block checksums, and names containing line breaks or other control
  characters.
- A `.par2` file built to be slow to read no longer stalls opening a set, the Log says when
  ModernPAR stops reading a badly damaged recovery file, and Cancel stops the read.
- Opening a damaged `.par2` file whose folder holds another set no longer shows the other
  set's files.
- PAR2 sets that name files with very long names, or names in an older text encoding, verify
  again: such a file shows as missing, and its data is still found if it was renamed.
- A PAR2 repair that stops partway no longer leaves empty files in place of the set's files,
  and on exFAT and FAT disks it removes the files it started.
- A PAR2 repair no longer loses a damaged file when the set itself has a file with the name
  the damaged one would be moved aside to (such as "name.1"), and never replaces a file when
  it moves a found copy into place.
- A PAR2 repair that could not make a missing file, because a file sits where its folder
  should be or the folder cannot be opened, now stops before moving anything and says why.
- The set header read "0 recovery (0%)" for a set that has recovery data when it was opened
  by its .par2 before its folder was granted, and stayed wrong after the grant, a verify, a
  repair and a relaunch. The set is read again once its folder can be read, and until then
  the header says "— recovery".
- A crafted or damaged PAR1 file that lists more than 255 files, or one file twice, is
  refused with a plain reason; before, it could stop the app or move an intact file aside.
- PAR1 sets near the format's 255-file limit create and repair without running out of open
  files, and a repair tries other parity volumes when the first ones chosen cannot solve the
  damage.
- A PAR1 file reached through a symbolic link is checked instead of reported missing, and one
  file that cannot be read no longer stops the whole verify.
- A PAR1 create fails, keeping nothing, if a file changes while the set is being made.
- PAR1 repair accepts every name the disk itself accepts, including long names in Chinese,
  Japanese or Korean on exFAT, Mac OS Extended and network disks.
- Unfinished hidden files left by a PAR1 repair that was stopped by a crash or a forced quit
  are removed the next time that set is repaired.
- An out-of-range "Files per recovery file" value no longer crashes the New PAR1 Set window.
- The volume labels in the New PAR1 Set window no longer wrap onto three lines.
- Settings ▸ PAR1 no longer says PAR1 creation is still to come.
- Extracting a zip whose entries differ only in the case of their names no longer replaces
  one file with another; the later file is saved as "name 2".
- A zip entry whose name can't be read is now counted as skipped, so the run reads as partial
  instead of complete.
- A zip that is cut short or damaged part-way now delivers the files extracted before that
  point, and the run still reads as failed; before, nothing was delivered. 7z archives behave
  the same way.
- A RAR file the disk refuses is no longer written under another name, and no longer hides a
  wrong password; entries with names too long to pass on whole are held back instead of being
  written under a cut name. On a network share or another non-Mac disk, names with characters
  Windows does not allow are saved with "_" in their place.
- "Extracted 9 of 4 files": folder entries of a RAR archive were counted as files.
- A RAR link whose stored target hides an end-of-text byte is held back instead of linking
  to, copying or changing another file, and a RAR symlink that climbs to the top of the
  output and back into its own folder is held back as well.
- Folders stored without any access permissions no longer leave the output locked or the
  working folder undeletable.
- A long extraction's working folder can no longer be cleared by another extraction that
  starts in the same destination.
- A file named `x.001` that isn't a regular file (such as a named pipe) can no longer hang a
  folder scan.
- A `/` or `\` followed by a combining accent is now read as a folder break everywhere, as the
  disk reads it: in RAR, zip and 7z names and link targets, PAR1 and PAR2 file names, SFV and
  MD5 entries and post-processing names. Such a name can no longer climb out of the output or
  the set's folder, replace another entry or lead through a link.
- A file in a folder whose name starts with a combining accent is now found by SFV and MD5
  checks and by Show in Finder.
- After an SFV or MD5 window had been open, set and archive windows showed Blocks Needed only
  past a horizontal scroller, even after a relaunch. Checksum lists now keep their own column
  widths, and a damaged stored layout is reset.
- A file a checksum list names but the check cannot find showed "Zero KB" in the Size column;
  it now shows a dash, as do a checksum list's files before they are checked. An empty file
  still shows its size.
- New windows no longer open shorter than the last one, shrinking towards the minimum size,
  or exactly on top of the previous window; they open at the last window's size and cascade.
- The New Set window's Output name field showed its own label ("name") beside its
  placeholder.

## [1.1.0] — 2026-09-15

Data-safety fixes and a new column. Two of these affect files you already have: sets created
with an empty file in the list recorded wrong checksums, and opening one repaired against it
automatically. If you made sets from a folder containing a hidden `.localized` file or a custom
icon, see the second and third entries below.

### Added
- The file list's "Blocks needed" column now shows how many recovery blocks each damaged or
  missing file needs; it always showed "—". PAR2 counts match par2cmdline's per-file report
  ("Found 91 of 100 data blocks" means 9 needed), take into account blocks found in other files
  (such as a partial copy under another name, or the backup an interrupted repair leaves
  behind), and clear once the file is repaired. A damaged or missing PAR1 file needs one block,
  since each PAR1 recovery volume restores one file.

### Fixed
- Fixed a crash (and a related silent-non-repair) when verifying or repairing a PAR2 set that
  lists a file as a non-recovery member — an "other file" recorded in the set but not
  protected by it. A crafted or third-party `.par2` could make the in-process engine crash the
  whole app on any such file with content, and a set whose only intact recoverable member was
  reported alongside an intact non-recovery file could be declared repaired without actually
  repairing a damaged file. Non-recovery files are now handled correctly: shown as "not in
  set", never counted toward the recovery verdict, and never renamed or recreated as a repair
  target.
- When the recovery set is intact but a non-recovery ("other") file listed in the set is
  missing or unreadable, the status now reads "Only non-recoverable files are missing" instead
  of overstating "All files are correct", and the file's row stays "not in set" rather than
  showing a spinner that never resolves.
- A PAR2 data file that is still present but holds none of its original data (overwritten or
  zero-filled) is now shown as damaged and reported as repaired afterwards. Before, its row
  kept a blank status and showed plain "OK" after the repair.
- Intact PAR2 files that can only be checked as a whole (empty files, or files whose block
  checksums are missing from the set) now show "OK" instead of a blank status.
- Creating a PAR2 set from files that included an empty (0-byte) file could record wrong
  checksums. Folders such as Documents and Downloads contain one (the hidden “.localized”
  file), as does any folder with a custom icon. The set then reported intact files as
  damaged, and repairing it rewrote them with shifted data, keeping the originals as
  “name.1”. Empty files are now left out of new PAR2 sets, as par2cmdline does, and the
  build window marks them before you create.
- PAR2 sets already made that way are now recognized when you open one, and ModernPAR no
  longer repairs against them. The window says the set records wrong checksums, that your
  files are most likely intact, and that the set should be made again; Repair is unavailable,
  and an explicit Verify runs without repairing. Before, opening such a set repaired it
  automatically — every time: it renamed each intact original to “name.1”, wrote a shifted
  copy over the original, and ended “Repair Failed.”. Delete that set's .par2 files and make
  the set again. If a repair already ran, each “.1” file is your intact original: delete the
  rewritten file and remove “.1” from the original's name.
- A file that changes size while a PAR2 set is being created, such as a download still in
  progress, now stops the create with a message. Before, the create finished with a set that
  could not verify or repair.
- A PAR2 create that failed because a set with the same name already existed deleted that
  existing set. It is now left untouched.
- Repairing a damaged file whose name on disk differs from the name in the `.par2` only by
  capitalisation (or by how the name is stored in Unicode) now works. Before, the file was
  scanned twice, its undamaged blocks were counted twice, and the repair failed after
  promising it could succeed.

## [1.0.1] — 2026-09-15

Fixes for the sandbox folder-access flow, prompted by user reports on r/macapps: windows
stuck on "Waiting to start" with no folder picker, and a lock icon read as "unrar disabled".

### Fixed
- The one-time folder-access panel is now shown even when "Run unattended" is on. The grant
  is a one-time capability prompt (remembered across launches; a parent folder covers
  everything inside it), not a per-run dialog, and suppressing it left unattended users with
  a window that never started and a picker that never appeared.
- A declined or missing folder grant no longer leaves the window saying "Waiting to start".
  The status line now reads "Folder access needed", and a banner explains that Full Disk
  Access does not apply to a sandboxed app, with a **Grant Folder Access…** button. The same
  command is in the File menu.
- Extracting an archive (⌘U, drop, or Finder open) now asks for the folder grant *before* the
  destination panel, so two consecutive open panels no longer look like one dialog repeating.

### Changed
- The folder-access panel says why it is asking and that Full Disk Access does not apply, and
  the "Run unattended" caption notes that this one-time panel is still shown.
- The pinned "Built-in Unrar" rule now has a caption under the rule list explaining that the
  lock means "part of the app, always runs last" rather than "disabled".
- In-app Help has a "Folder access" section; the README has a matching FAQ.
- Added SECURITY.md with private vulnerability reporting instructions.

## [1.0.0] — 2026-06-13

ModernPAR 1.0 — the first stable release.

### Added
- The ModernPAR app icon, so the app finally has its own identity in the Dock, Finder,
  and the About window.

Everything from the 0.1.x line is here and stable: PAR2 and native PAR1 verify, repair,
and create; RAR and ZIP extraction; the automatic verify-repair-extract loop; and signed,
notarized Sparkle auto-updates.

## [0.1.2] — 2026-06-13

### Changed
- Software-update prompts now include a "What's New" summary: Sparkle's update dialog shows
  the release notes for each version, taken from this changelog and embedded in the signed
  appcast, so you can see what changed before installing.

## [0.1.1] — 2026-06-13

Cut to exercise the live Sparkle update channel end to end: an installed v0.1.0
detects this release, downloads the EdDSA-signed DMG, verifies the signature,
installs, and relaunches as 0.1.1. This is the final Phase 9 exit item — the
auto-update path validated against the production feed.

### Added
- This changelog.

There are no functional changes in this release; it exists to validate the
update channel.

## [0.1.0] — 2026-06-12

Initial public release — a native arm64 macOS rewrite of MacPAR deLuxe 5.1.1 in
Swift 6 + SwiftUI, no Rosetta required.

### Added
- PAR2 verify, repair, and create (par2cmdline-turbo 1.4.0 embedded in-process;
  `HelperProcessEngine` subprocess fallback behind the same protocol).
- Native PAR1 verify, repair, and create (pure-Swift GF(256) Reed–Solomon, every
  constant pinned against the original Intel `par`).
- RAR extraction (RARLAB UnRAR, extract-only) and ZIP extraction (system
  libarchive); legacy RAR filename-encoding recovery.
- The full MacPAR loop — open → auto-verify → auto-repair → post-process
  extraction — from drop, Open, ⌘O, and Finder double-click.
- Six preferences tabs with a rule editor; renamed-file detection; in-app Help.
- Sandboxed, Hardened-Runtime, notarized + stapled DMG with Sparkle 2 EdDSA
  auto-updates; Acknowledgements view carrying the GPL-2.0, UnRAR, and Sparkle
  license texts.

[2.0.0]: https://github.com/smandable/ModernPAR/releases/tag/v2.0.0
[1.1.0]: https://github.com/smandable/ModernPAR/releases/tag/v1.1.0
[1.0.1]: https://github.com/smandable/ModernPAR/releases/tag/v1.0.1
[1.0.0]: https://github.com/smandable/ModernPAR/releases/tag/v1.0.0
[0.1.2]: https://github.com/smandable/ModernPAR/releases/tag/v0.1.2
[0.1.1]: https://github.com/smandable/ModernPAR/releases/tag/v0.1.1
[0.1.0]: https://github.com/smandable/ModernPAR/releases/tag/v0.1.0
