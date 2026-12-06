import ModernPARCore
import SwiftUI

/// Inline help covering the core flows — the original shipped a Help book; ModernPAR keeps
/// it in-app (no WebKit, no external book). Reachable from Help ▸ ModernPAR Help (⌘?).
/// (ROADMAP Phase 8)
public struct HelpView: View {
    public init() {}

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("ModernPAR Help")
                    .font(.title.bold())

                section(
                    "Verifying and repairing",
                    """
                    Open a .par2 or .par file (⌘O), drop it on a window or the Dock icon, or \
                    double-click it in Finder. ModernPAR verifies the set's files immediately \
                    and — when "Repair automatically" is on — repairs damaged or missing \
                    files from the recovery data. Files that only need their name fixed are \
                    renamed. Damaged originals are kept beside the repaired files with a \
                    ".1" suffix. PAR2 sets repair through the embedded par2cmdline-turbo \
                    engine; PAR1 sets (.par/.pNN) repair through ModernPAR's own native \
                    engine — no Rosetta involved.

                    Open a folder the same way and every PAR set in it opens, each in its \
                    own window — and the sets in its subfolders too, unless "When opening a \
                    folder, also open the sets in its subfolders" is off (Settings ▸ \
                    Other). ModernPAR asks before opening more than 10 windows. Hidden \
                    folders, packages and symbolic links are not looked into, and one \
                    folder grant covers every set inside it.
                    """)

                section(
                    "Checking SFV and MD5 files",
                    """
                    Open an .sfv or .md5 checksum file the same ways you open a PAR set — \
                    ⌘O, a drop, a double-click (ModernPAR is offered under Open With), the \
                    Finder service, or a folder that holds one and no PAR set. ModernPAR \
                    reads every file the checksum file lists in its folder and marks each \
                    one OK, bad checksum, or missing. A checksum file has no recovery data, \
                    so nothing can be repaired: Verify checks again. When every file is \
                    correct, post-processing runs just as after a clean PAR verify, so an \
                    .sfv beside a RAR set can go straight on to extraction. Names that lead \
                    outside the checksum file's folder are listed but never read, and a \
                    name that is not valid UTF-8 is read as Windows-1252.
                    """)

                section(
                    "Folder access (the one-time prompt)",
                    """
                    ModernPAR is sandboxed, so macOS lets it read and write only the \
                    folders you grant. The first time you open a set or archive in a \
                    folder, a panel pre-selected to that folder asks you to grant access — \
                    click Grant Access. The grant is remembered across launches, and \
                    granting a parent folder (your download folder, say) covers everything \
                    inside it. Full Disk Access and Finder permissions do not apply to a \
                    sandboxed app. If a window says "Folder access needed", click Grant \
                    Folder Access… in the window or in the File menu.
                    """)

                section(
                    "Extracting archives",
                    """
                    Extract RAR, zip and 7z archives with ⌘U, by dropping them, or \
                    automatically after a successful check (see Post-processing). Any \
                    volume of a multi-part set works — extraction starts from the set's \
                    first volume, including name.001 and name.7z.001 splits and \
                    self-extracting RAR .exe archives. Password-protected and \
                    encrypted-header RAR and zip archives prompt once per archive; \
                    encrypted 7z archives cannot be extracted (ModernPAR says so and \
                    leaves the archive untouched). Settings ▸ Extraction controls where \
                    output lands and what happens on name conflicts for every archive, and \
                    whether a RAR set's volumes are kept after a successful extraction. With "Move PAR files to the Trash after a \
                    successful repair or extraction" on (Settings ▸ Basic), a set's PAR \
                    files also go to the Trash once a damaged set is repaired, or once a \
                    set whose files are all correct (or were repaired) has its whole archive extracted \
                    from the set's window. A partial extraction keeps them, and so does a \
                    set that only verifies clean.
                    """)

                section(
                    "Post-processing rules",
                    """
                    After a set verifies or repairs successfully, the first rule (top to \
                    bottom) whose file-name pattern matches a file in the set fires — one \
                    rule per set. Rules extract with the built-in Unrar, Unzip and 7-Zip \
                    engines, open the matched file, or hand it to an application of your choice. Manage \
                    rules in Settings ▸ Post-processing; the built-in Unrar rule (shown \
                    with a lock) is part of the app — always last, never removable, and \
                    never disabled. Trigger rules manually with Operation ▸ Apply Rule \
                    when automatic post-processing is off. The standard rules extract \
                    .zip files, .7z files and the first volume of a split 7z \
                    (name.7z.001) before the built-in Unrar rule.
                    """)

                section(
                    "Creating recovery sets",
                    """
                    File ▸ New PAR 2 Set (⇧⌘S) or New PAR 1 Set opens a build window: add \
                    files or folders, pick the redundancy (PAR2) or the number of parity \
                    volumes (PAR1), and Create. A PAR2 set can span subfolders: a folder is \
                    added with everything inside it, files from several subfolders share \
                    their common folder, and the set stores each file by its path inside \
                    that folder, where the recovery files are written. Hidden files and \
                    symbolic links are left out. A PAR1 set holds files from one folder \
                    only. The recovery files verify cleanly in other PAR tools. \
                    Empty (0-byte) files are left out of PAR2 sets — they hold no data to \
                    protect, and par2cmdline and the original MacPAR deLuxe skip them too. \
                    PAR1 sets include them.
                    """)

                section(
                    "Notifications",
                    """
                    When a verify, repair or create finishes, ModernPAR posts a \
                    notification with the set's name: all files correct, repaired, repair \
                    not possible (with how many more recovery blocks the set needs), set \
                    created, or failed — click it, or Show in Finder, to reveal the set (or \
                    its folder, once the PAR files have gone to the Trash). While ModernPAR \
                    is the active app the notification goes quietly to Notification Center, \
                    without a banner or sound. When a successful check goes on to extract an \
                    archive, the "Extraction finished" notification covers the whole run. A \
                    cancelled run posts nothing. Turn them off or change their style in System Settings ▸ \
                    Notifications ▸ ModernPAR.
                    """)

                section(
                    "Preferences",
                    """
                    ModernPAR ▸ Settings (⌘,) mirrors the original's six panes: Basic \
                    (automatic repair, par-file cleanup, unattended operation), Par 1 and \
                    Par 2 creation defaults, Extraction (destination, conflicts, segments, \
                    legacy file-name encodings), Post-processing rules, and Other \
                    (one-by-one vs simultaneous processing, and CPU cores). "Limit PAR2 \
                    processing to N of the CPU cores" caps the cores a PAR2 repair or \
                    create uses to compute recovery data, which keeps the Mac responsive \
                    during a long run; reading and checking files runs alongside, so a run \
                    can use a little more. A verify reads at most two files at a time, or \
                    one at a limit of 1, which can help on a slow or network disk. A change \
                    applies to the next run that starts. PAR1 sets always use a single core.
                    """)

                section(
                    "Keyboard shortcuts",
                    """
                    ⌘O Open and repair · ⌘U Extract archive · ⇧⌘S New PAR 2 set · \
                    ⌘K Verify only · ⌘R Repair again · ⌘. Cancel · ⌘, Settings
                    """)

                section(
                    "Finder",
                    """
                    Right-click in Finder and look under Services at the bottom of the menu \
                    (also in Finder ▸ Services). "Verify or Extract with ModernPAR" appears \
                    for .par2 and .par files, RAR, zip and 7z archives, and folders, and does \
                    exactly what opening them in ModernPAR does — selecting every volume \
                    of a set opens it once. "Create PAR2 Set with ModernPAR" appears for \
                    any selection and opens a build window with those files and folders \
                    added, as when you drop them. Turn either command on or \
                    off in System Settings ▸ Keyboard ▸ Keyboard Shortcuts… ▸ Services, \
                    under Files and Folders.
                    """)
            }
            .frame(maxWidth: 560, alignment: .leading)
            .padding(24)
        }
        .frame(minWidth: 520, idealWidth: 620, minHeight: 480, idealHeight: 640)
    }

    private func section(_ title: String, _ body: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            Text(body).foregroundStyle(.secondary)
        }
    }
}
