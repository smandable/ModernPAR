import AppKit
import ModernPARCore
import QuickLook
import SwiftUI

/// The file list: status icon, name, size, blocks-needed. SwiftUI `Table` at the PAR2 32 768-row
/// limit is the top UI performance risk (ARCHITECTURE.md §7.2) — stable ids + equatable rows +
/// event coalescing in `OperationSession` are the mitigations; an `NSTableView` representable is
/// the escape hatch kept in reserve.
public struct FileTable: View {
    let rows: [FileEntry]
    @Binding var selection: Set<UUID>
    /// The header the user last clicked; empty until then, which keeps the rows in the
    /// session's Finder name order. Lives as long as the window, never persisted.
    @State private var sortOrder: [FileEntryComparator] = []
    /// Remembers the sorted order between updates — a verify redraws the list many times a
    /// second, and most redraws change no sort key.
    @State private var sorter = FileListSorter()
    /// Column order/visibility/width persist app-wide (ROADMAP Phase 7 "column-width
    /// persistence"; the original's NSTableView autosave): one store for the lists with a
    /// Blocks needed column, another for checksum lists. A table restores the widths it is
    /// given as they are, so a two-column list's wide Name, read by a three-column list,
    /// pushed Blocks needed out of view (`FileTableColumnStore`).
    @AppStorage(FileTableColumnStore.setListKey)
    private var columnCustomization: TableColumnCustomization<FileEntry>
    @AppStorage(FileTableColumnStore.checksumListKey)
    private var checksumColumnCustomization: TableColumnCustomization<FileEntry>

    /// The folder the set's files live in; nil when there is none to reach (no set open, or
    /// the window lists an archive's entries), which disables Show in Finder and Quick Look.
    let setFolder: URL?
    /// The file Quick Look is showing, and the files it can page through.
    @State private var previewURL: URL?
    @State private var previewItems: [URL] = []
    /// Keeps the set's folder readable while the Quick Look panel is up.
    @State private var previewAccess: SetFolderAccess?
    /// This list's identity for `QuickLookOwner`.
    @State private var listID = UUID()

    /// What the list holds — a set's files or an archive's entries — which decides the
    /// status words and the Status column's grouping.
    let kind: FileListKind

    /// Writes a line to the window's output log (a file action that did not take the whole
    /// selection says so there).
    let log: ((String) -> Void)?

    /// What an empty list says when the window has something open; nil when it has nothing.
    let placeholder: EmptyListPlaceholder?

    init(
        rows: [FileEntry], selection: Binding<Set<UUID>>, setFolder: URL? = nil,
        kind: FileListKind = .recoverySet, log: ((String) -> Void)? = nil,
        placeholder: EmptyListPlaceholder? = nil
    ) {
        self.rows = rows
        self._selection = selection
        self.setFolder = setFolder
        self.kind = kind
        self.log = log
        self.placeholder = placeholder
        FileTableColumnStore.repairOnce()
    }

    public var body: some View {
        let displayed = sorter.arrange(rows, by: sortOrder.first.map { $0.with(kind: kind) })
        // Once per redraw; it touches no disk. The File menu and Space both need it.
        let canOpen = canOpenSelection(displayed)
        Group {
            table(displayed)
        }
        .accessibilityLabel(kind.listLabel)
        // Keep the clicked header's indicator when the window turns from a set into an
        // archive listing (a chained extraction): the columns' comparators carry the kind.
        .onChange(of: kind) { _, kind in
            sortOrder = sortOrder.map { $0.with(kind: kind) }
        }
        // Right-click acts on the clicked row, or on the whole selection when the clicked
        // row is part of it; a double-click shows the file in Finder.
        .contextMenu(forSelectionType: UUID.self) { ids in
            let targets = entries(displayed, ids)
            if !targets.isEmpty {
                let canOpen = MemberFileActions.canOpen(targets, setFolder: setFolder)
                Button(MemberFileActions.title("Show in Finder", selected: targets.count)) {
                    MemberFileActions.reveal(targets, setFolder: setFolder, log: log)
                }
                .disabled(!canOpen)
                Button(MemberFileActions.title("Quick Look", selected: targets.count)) {
                    showQuickLook(targets)
                }
                .disabled(!canOpen)
                Divider()
                Button(targets.count == 1 ? "Copy Name" : "Copy Names") {
                    MemberFileActions.copyNames(targets)
                }
            }
        } primaryAction: { ids in
            MemberFileActions.reveal(entries(displayed, ids), setFolder: setFolder, log: log)
        }
        // Space toggles Quick Look, as in Finder.
        .onKeyPress(.space) {
            guard previewURL != nil || canOpen else { return .ignored }
            toggleQuickLook(displayed)
            return .handled
        }
        .quickLookPreview($previewURL, in: previewItems)
        .onChange(of: previewURL) { _, url in
            if url == nil {
                QuickLookOwner.shared.release(listID)
                endPreviewAccess()
            } else {
                QuickLookOwner.shared.claim(listID)
            }
        }
        .onChange(of: selection) { _, _ in
            // Like Finder: while the panel is up, it follows the selection.
            guard previewURL != nil else { return }
            let selected = entries(displayed, selection)
            if MemberFileActions.canOpen(selected, setFolder: setFolder) {
                showQuickLook(selected, quietly: true)
            }
        }
        .onDisappear {
            // A closing window takes its preview down: the panel would otherwise stay up on a
            // file whose folder access just ended.
            QuickLookOwner.shared.close(ifOwnedBy: listID)
            endPreviewAccess()
        }
        .focusedSceneValue(
            \.fileRowActions,
            FileRowActions(
                revealSelection: canOpen
                    ? {
                        MemberFileActions.reveal(
                            entries(displayed, selection), setFolder: setFolder, log: log)
                    } : nil,
                toggleQuickLook: previewURL != nil || canOpen
                    ? { toggleQuickLook(displayed) } : nil,
                selectionCount: selection.count)
        )
        // Edit ▸ Copy (⌘C) on a focused table copies the selected file names — the
        // original's "Copy selected file names to clipboard" (v3.7; doc-01 §7.1).
        // In display order, so a paste matches what the list shows. The list is built only
        // when something is copied (the argument is an autoclosure), not on redraw.
        .copyable(entries(displayed, selection).map(\.name))
        .overlay {
            if rows.isEmpty, let placeholder {
                ContentUnavailableView(
                    placeholder.title, systemImage: placeholder.systemImage,
                    description: Text(placeholder.message))
            } else if rows.isEmpty {
                EmptyWindowPlaceholder()
            }
        }
    }

    /// The list with its columns. A checksum file has no recovery blocks to need, so its list
    /// leaves out Blocks needed — as a second table rather than a conditional column, which
    /// a column builder only takes from macOS 14.4.
    @ViewBuilder
    private func table(_ displayed: SortedRows) -> some View {
        if kind == .checksumList {
            Table(
                displayed, selection: $selection, sortOrder: $sortOrder,
                columnCustomization: $checksumColumnCustomization
            ) {
                columns
            }
        } else {
            Table(
                displayed, selection: $selection, sortOrder: $sortOrder,
                columnCustomization: $columnCustomization
            ) {
                columns
                blocksNeededColumn
            }
        }
    }

    @TableColumnBuilder<FileEntry, FileEntryComparator>
    private var columns: some TableColumnContent<FileEntry, FileEntryComparator> {
        // The title is drawn clear: the icon column shows only the sort indicator, while
        // VoiceOver reads the header as "Status".
        TableColumn(
            Text("Status").foregroundStyle(.clear),
            sortUsing: FileEntryComparator(.status, kind: kind)
        ) { row in
            StatusIconImage(icon: row.status.icon, text: row.status.statusText(in: kind))
        }
        // Wide enough for the header's sort indicator next to the icon.
        .width(40)
        .customizationID("status")
        .disabledCustomizationBehavior(.visibility)

        // Usenet names differ at the end (part01, part02), so a name too long for the column
        // loses its middle, not its end; the tooltip has it whole.
        TableColumn("Name", sortUsing: FileEntryComparator(.name, kind: kind)) { row in
            Text(row.name)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(row.name)
        }
        .width(min: 120, ideal: 320)
        .customizationID("name")

        TableColumn("Size", sortUsing: FileEntryComparator(.size, kind: kind)) { row in
            Text(row.sizeText)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .accessibilityLabel(row.sizeIsKnown ? row.sizeText : "Size not known")
        }
        // Narrow, with a maximum, so the window's width goes to Name.
        .width(min: 70, ideal: 80, max: 120)
        .customizationID("size")
    }

    private var blocksNeededColumn: some TableColumnContent<FileEntry, FileEntryComparator> {
        TableColumn("Blocks Needed", sortUsing: FileEntryComparator(.blocksNeeded, kind: kind)) {
            row in
            Text(row.blocksNeeded == 0 ? "—" : row.blocksNeeded.formatted())
                .monospacedDigit()
                .foregroundStyle(.secondary)
                // Spoken only when there is a need: "3 blocks needed", not "em dash".
                .accessibilityLabel(FileEntry.blocksNeededText(row.blocksNeeded))
                .accessibilityHidden(row.blocksNeeded == 0)
        }
        .width(min: 90, ideal: 100, max: 120)
        .customizationID("blocksNeeded")
    }

    /// The rows with these ids, in display order.
    private func entries(_ displayed: SortedRows, _ ids: Set<UUID>) -> [FileEntry] {
        guard !ids.isEmpty else { return [] }
        return displayed.filter { ids.contains($0.id) }
    }

    /// Runs once per redraw (it feeds the File menu), so it checks no disk and stops at the
    /// first openable selected row instead of collecting the selection.
    private func canOpenSelection(_ displayed: SortedRows) -> Bool {
        guard setFolder != nil, !selection.isEmpty else { return false }
        return displayed.contains {
            !$0.status.isMissingFromDisk && selection.contains($0.id)
        }
    }

    private func toggleQuickLook(_ displayed: SortedRows) {
        if previewURL != nil {
            previewURL = nil
        } else {
            showQuickLook(entries(displayed, selection))
        }
    }

    /// Opens (or retargets) the Quick Look panel on the files that are there to read. With
    /// none — all missing, or the folder grant gone — it beeps instead of showing an empty
    /// panel; `quietly` (the panel following the selection) leaves the panel as it is.
    private func showQuickLook(_ targets: [FileEntry], quietly: Bool = false) {
        guard let setFolder else {
            if !quietly { NSSound.beep() }
            return
        }
        let access = SetFolderAccess(folder: setFolder)
        let found = MemberFileActions.lookUp(targets, in: setFolder, readable: true)
        if !quietly, let note = MemberFileActions.limitNote(found, action: "Quick Look") {
            log?(note)
        }
        let urls = found.urls
        guard let first = urls.first else {
            access.end()
            if !quietly { NSSound.beep() }
            return
        }
        previewAccess?.end()
        previewAccess = access
        previewItems = urls
        previewURL = first
    }

    private func endPreviewAccess() {
        previewAccess?.end()
        previewAccess = nil
    }
}

/// Reaches the focused window's file list from the File menu: Show in Finder and Quick Look
/// on the selection. A nil action means the item is unavailable right now.
public struct FileRowActions {
    public let revealSelection: (() -> Void)?
    public let toggleQuickLook: (() -> Void)?
    /// How many rows are selected, for the menu titles.
    public let selectionCount: Int
    public init(
        revealSelection: (() -> Void)?, toggleQuickLook: (() -> Void)?, selectionCount: Int = 0
    ) {
        self.revealSelection = revealSelection
        self.toggleQuickLook = toggleQuickLook
        self.selectionCount = selectionCount
    }
}

/// Reaches the focused window's file table from the Edit menu (Select All Non-OK).
public struct FileTableActions {
    public let selectAllNonOK: () -> Void
    public init(selectAllNonOK: @escaping () -> Void) {
        self.selectAllNonOK = selectAllNonOK
    }
}

extension FocusedValues {
    @Entry public var fileTableActions: FileTableActions?
    @Entry public var fileRowActions: FileRowActions?
}

extension FileEntryComparator {
    fileprivate func with(kind: FileListKind) -> FileEntryComparator {
        var copy = self
        copy.kind = kind
        return copy
    }
}

/// Where the file lists keep their column state, and the repair of a value a checksum list
/// wrote into the store the other lists read (before each had its own): its Name width was
/// the whole list, so a set window restored it and Blocks needed sat off the right edge, in
/// every window and across launches.
@MainActor
enum FileTableColumnStore {
    /// The lists with a Blocks needed column: a set's files and an archive's entries.
    static let setListKey = "FileTableColumns"
    /// Checksum (SFV, MD5) lists, which have no Blocks needed column.
    static let checksumListKey = "ChecksumTableColumns"

    /// The column layout the stored widths were written for. Released versions gave Name,
    /// Size and Blocks needed a third of the list each, and a table restores stored widths
    /// as they are, so without a reset an upgraded copy would keep the narrow Name.
    static let layoutVersionKey = "FileTableColumnLayoutVersion"
    static let layoutVersion = 1

    private static var repaired = false

    /// Discards a damaged stored value once per launch, before a list first reads it.
    static func repairOnce(in defaults: UserDefaults = .standard) {
        guard !repaired else { return }
        repaired = true
        discardTwoColumnState(in: defaults)
        resetWidthsForNewLayout(in: defaults)
    }

    /// Once, for a value written before Name took the width: forgets the stored widths and
    /// keeps the column order and which columns are hidden.
    static func resetWidthsForNewLayout(in defaults: UserDefaults) {
        guard defaults.integer(forKey: layoutVersionKey) < layoutVersion else { return }
        defaults.set(layoutVersion, forKey: layoutVersionKey)
        guard let data = defaults.data(forKey: setListKey) else { return }
        if let stripped = withoutWidths(data) {
            defaults.set(stripped, forKey: setListKey)
        } else {
            defaults.removeObject(forKey: setListKey)
        }
    }

    /// The stored column state with every column's width taken out; nil when it is not
    /// the shape SwiftUI writes.
    nonisolated static func withoutWidths(_ data: Data) -> Data? {
        guard var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let states = root["perColumnState"] as? [Any]
        else { return nil }
        root["perColumnState"] = states.map { entry -> Any in
            guard var state = entry as? [String: Any] else { return entry }
            state.removeValue(forKey: "currentWidth")
            return state
        }
        return try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    /// Removes the set lists' stored state when a two-column list wrote it; the lists then
    /// start from their default widths.
    static func discardTwoColumnState(in defaults: UserDefaults) {
        guard let data = defaults.data(forKey: setListKey), wasWrittenWithoutBlocksNeeded(data)
        else { return }
        defaults.removeObject(forKey: setListKey)
    }

    /// Whether stored column state records widths but nothing for Blocks needed: a
    /// three-column list records every one of its columns once it has laid them out (a
    /// hidden column too), so only a list without that column writes such a value.
    nonisolated static func wasWrittenWithoutBlocksNeeded(_ data: Data) -> Bool {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let states = root["perColumnState"] as? [Any]
        else { return false }
        var ids: Set<String> = []
        var recordsWidths = false
        for case let entry as [String: Any] in states {
            if let base = entry["base"] as? [String: Any],
                let explicit = base["explicit"] as? [String: Any],
                let id = explicit["_0"] as? String
            {
                ids.insert(id)
            }
            if entry["currentWidth"] != nil { recordsWidths = true }
        }
        return recordsWidths && !ids.contains("blocksNeeded")
    }
}
