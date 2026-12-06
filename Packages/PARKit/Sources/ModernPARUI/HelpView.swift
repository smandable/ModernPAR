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

                Text(Self.introduction)
                    .foregroundStyle(.secondary)

                ForEach(Self.sections, id: \.title) { section in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(section.title).font(.headline)
                        Text(section.body).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: 560, alignment: .leading)
            .padding(24)
        }
        .frame(minWidth: 520, idealWidth: 620, minHeight: 480, idealHeight: 640)
    }

    /// The opening paragraph.
    static let introduction = """
        ModernPAR checks files against their PAR2 or PAR1 recovery set and \
        repairs whatever is damaged or missing. It also makes new recovery sets, \
        checks files against SFV and MD5 checksum files, and extracts RAR, zip \
        and 7z archives. Open a file or folder with ⌘O, or drop it on a window, \
        and ModernPAR starts on it straight away.
        """

    /// Each section's heading and text, in order.
    static let sections: [(title: String, body: String)] = [
        (
            "Verifying and repairing",
            """
            Open a .par2 or .par file (⌘O), drop it on a window or the Dock icon, or \
            double-click it in Finder. ModernPAR verifies the set's files immediately \
            and — when "Repair automatically after verifying" is on (Settings ▸ \
            Basic) — repairs damaged or missing files from the recovery data. Files \
            that only need their name fixed are renamed. Damaged originals are kept \
            beside the repaired files with a ".1" suffix.

            Open a folder the same way and every PAR set in it opens, each in its \
            own window — and the sets in its subfolders too, unless "When opening a \
            folder, also open the sets in its subfolders" is off (Settings ▸ \
            Other). ModernPAR asks before opening more than 10 windows. Hidden \
            folders, packages and symbolic links are not looked into, and one \
            folder grant covers every set inside it.

            File ▸ Open Recent lists the last ten things you opened; Clear Menu \
            empties it. An item that has been moved to the Trash or deleted, or is \
            on a disk that is not connected, says so and leaves the list. When the \
            front window is still empty, File ▸ Open…, Open Recent and Extract \
            Archive… open into it, and New PAR2 Set and New PAR1 Set take its place, \
            rather than leaving it behind. A window restored at launch lists its set \
            but does not check it until you click Verify; its status line says "Not \
            verified yet".
            """
        ),
        (
            "Reading the file list",
            """
            Each file has a status icon; point at it to see the status in words. \
            A green check mark is a correct file, including one repaired or renamed \
            by this run. A yellow triangle is a damaged or missing file the recovery \
            data can rebuild, and a red octagon one it cannot. A grey question mark \
            is a file the set names but holds no recovery data for, and a dotted \
            circle a file not checked yet. In an archive's list the check mark means \
            extracted, the red octagon could not be extracted, and the question mark \
            skipped. In a checksum file's list the red octagon is a bad checksum or \
            a missing file, and the triangle a file that could not be read.

            Blocks Needed shows, for each damaged or missing file, how many recovery \
            blocks its repair takes; a dash means none. A set can be repaired when \
            it holds at least as many recovery blocks as its files need together. \
            Click a column header to sort by that column, and again to reverse the \
            order. Column widths and order are remembered.

            Double-click a file to show it in Finder. Space or ⌘Y opens Quick Look \
            on the selected files, and the preview follows the selection. ⌘C copies \
            the selected names. The right-click menu has Show in Finder, Quick Look \
            and Copy Name, and the File menu has the first two. A file missing from \
            the disk cannot be shown, and neither can the entries of an archive. \
            Edit ▸ Select Files with Problems selects every file with a problem: \
            damaged, missing, or suspect.

            The status line under the list says how a run ended: a green check mark \
            for success, a red octagon for a failure, and a yellow triangle when a \
            repair is possible; while a run goes it shows how far it has got. The \
            Log button in the toolbar, or View ▸ Show Log, shows or hides the Log \
            below the list: what ModernPAR and its engine report during a run, \
            including why a run failed. Drag the divider above it to make it taller. \
            New set windows open with the Log as you last left it. Right-click the \
            toolbar (or choose View ▸ Customize Toolbar…) to show its buttons as \
            icons and text, or to arrange them.

            The toolbar's Verify button verifies the set and, with "Repair \
            automatically after verifying" on, repairs what it can; a set whose \
            files are all correct then goes on to post-processing. Operation ▸ \
            Verify Only (⌘K) only checks: it never repairs or post-processes. When a \
            verify finds damage and does not repair it, the toolbar shows Repair \
            instead, and Operation ▸ Verify and Repair (⌘R) verifies and repairs \
            whatever the setting.

            A set made by ModernPAR 1.0.1 or earlier that includes an empty file \
            recorded wrong checksums. Such a set opens with the warning "This \
            recovery set records wrong checksums": your files are most likely \
            intact, but a verify reports some of them as damaged, so ModernPAR only \
            verifies the set and never repairs it, since a repair would overwrite \
            correct files. To protect the files again, click Make a New Set… in the \
            warning, or choose File ▸ New PAR2 Set.
            """
        ),
        (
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
            """
        ),
        (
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
            """
        ),
        (
            "Extracting archives",
            """
            Extract RAR, zip and 7z archives with ⌘U, by dropping them, or \
            automatically after a successful check (see Post-processing rules); \
            Operation ▸ Extract, or the toolbar's Extract button, extracts the open \
            archive again. Any \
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
            """
        ),
        (
            "Post-processing rules",
            """
            After a set verifies or repairs successfully, the first rule (top to \
            bottom) whose file-name pattern matches a file in the set fires — one \
            rule per set. Rules extract with the built-in Unrar, Unzip and 7-Zip \
            engines, open the matched file, or hand it to an application of your choice. Manage \
            rules in Settings ▸ Post-Processing: New Rule… adds one; double-click a \
            rule, or select it and press Return, to edit it; the Delete key removes \
            it; drag rules into order; and Restore Defaults… puts back the standard \
            rules. The built-in Unrar rule (shown with a lock) is part of the app — \
            always last, never removable, and never disabled. Run the rules by hand \
            with Operation ▸ Run Post-Processing when automatic post-processing is \
            off. The standard rules extract \
            .zip files, .7z files and the first volume of a split 7z \
            (name.7z.001) before the built-in Unrar rule.
            """
        ),
        (
            "Creating recovery sets",
            """
            File ▸ New PAR2 Set (⇧⌘S) or New PAR1 Set opens a build window: add \
            files or folders (drop them, or choose Operation ▸ Add Files…, ⇧⌘A), \
            pick the redundancy (PAR2) or the number of recovery files (PAR1), and \
            click Create in the toolbar or choose Operation ▸ Create Set (⌘↩). A PAR2 set can span subfolders: a folder is \
            added with everything inside it, files from several subfolders share \
            their common folder, and the set stores each file by its path inside \
            that folder, where the recovery files are written. Hidden files and \
            symbolic links are left out. A PAR1 set holds files from one folder \
            only. The recovery files verify cleanly in other PAR tools. \
            Empty (0-byte) files are left out of PAR2 sets — they hold no data to \
            protect, and par2cmdline and the original MacPAR deLuxe skip them too. \
            PAR1 sets include them.

            For a PAR2 set, the redundancy is how much recovery data to make, as a \
            share of the files' data. The files are divided into blocks, and each \
            damaged block takes one recovery block to repair: Automatic picks a \
            block size that suits the set, and a smaller block wastes less recovery \
            data on small damage but makes more blocks to compute. The recovery \
            data is spread over several recovery files. With "Limit to largest data \
            file" none is larger than the largest file in the set; with "Uniform \
            size" all are the same size; and when you choose the number of recovery \
            files they are always uniform. The summary under the options shows the \
            blocks and the recovery files the set will have before you create it. \
            A new build window starts from the defaults in Settings ▸ PAR2 or \
            PAR1.
            """
        ),
        (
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
            canceled run posts nothing. Turn them off or change their style in System Settings ▸ \
            Notifications ▸ ModernPAR.
            """
        ),
        (
            "Settings",
            """
            ModernPAR ▸ Settings (⌘,) has six tabs: Basic (what new windows are, \
            automatic repair, PAR file cleanup, unattended operation), PAR1 and \
            PAR2 creation defaults, Extraction (destination, conflicts, segments, \
            legacy file-name encodings), Post-Processing rules, and Other \
            (one-by-one vs simultaneous processing, and CPU cores). With "Limit the \
            CPU cores PAR2 uses" on, the CPU cores setting caps the cores a PAR2 \
            repair or create uses to compute recovery data, which keeps the Mac responsive \
            during a long run; reading and checking files runs alongside, so a run \
            can use a little more. A verify reads at most two files at a time, or \
            one at a limit of 1, which can help on a slow or network disk. A change \
            applies to the next run that starts. PAR1 sets always use a single core.
            """
        ),
        (
            "Keyboard shortcuts",
            """
            ⌘N New window · ⌘O Open · ⌘U Extract Archive · ⇧⌘S New PAR2 Set · \
            ⌘R Verify and Repair · ⌘K Verify Only · ⇧⌘A Add Files and ⌘↩ Create \
            Set (in a build window) · ⌘. Cancel Operation · Space or ⌘Y Quick Look \
            · ⌘C Copy the selected file names · ⌘, Settings · ⌘? ModernPAR Help
            """
        ),
        (
            "Finder",
            """
            Right-click in Finder and look under Services at the bottom of the menu \
            (also in Finder ▸ Services). "Verify or Extract with ModernPAR" appears \
            for .par2 and .par files, .sfv and .md5 files, RAR, zip and 7z archives, \
            and folders, and does \
            exactly what opening them in ModernPAR does — selecting every volume \
            of a set opens it once. "Create PAR2 Set with ModernPAR" appears for \
            any selection and opens a build window with those files and folders \
            added, as when you drop them. Turn either command on or \
            off in System Settings ▸ Keyboard ▸ Keyboard Shortcuts… ▸ Services, \
            under Files and Folders.
            """
        ),
    ]
}
