import ModernPARCore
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
    /// persistence"; the original's NSTableView autosave).
    @AppStorage("FileTableColumns")
    private var columnCustomization: TableColumnCustomization<FileEntry>

    public init(rows: [FileEntry], selection: Binding<Set<UUID>>) {
        self.rows = rows
        self._selection = selection
    }

    public var body: some View {
        let displayed = sorter.arrange(rows, by: sortOrder.first)
        Table(
            displayed, selection: $selection, sortOrder: $sortOrder,
            columnCustomization: $columnCustomization
        ) {
            TableColumn("", sortUsing: FileEntryComparator(.status)) { row in
                StatusIconImage(icon: row.status.icon)
            }
            // Wide enough for the header's sort indicator next to the icon.
            .width(40)
            .customizationID("status")
            .disabledCustomizationBehavior(.visibility)

            TableColumn("Name", sortUsing: FileEntryComparator(.name)) { row in
                Text(row.name)
            }
            .customizationID("name")

            TableColumn("Size", sortUsing: FileEntryComparator(.size)) { row in
                Text(row.sizeBytes.formatted(.byteCount(style: .file)))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .width(min: 80, ideal: 90)
            .customizationID("size")

            TableColumn("Blocks needed", sortUsing: FileEntryComparator(.blocksNeeded)) { row in
                Text(row.blocksNeeded == 0 ? "—" : row.blocksNeeded.formatted())
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .width(min: 90, ideal: 100)
            .customizationID("blocksNeeded")
        }
        // Edit ▸ Copy (⌘C) on a focused table copies the selected file names — the
        // original's "Copy selected file names to clipboard" (v3.7; doc-01 §7.1).
        // In display order, so a paste matches what the list shows.
        .copyable(displayed.filter { selection.contains($0.id) }.map(\.name))
        .overlay {
            if rows.isEmpty {
                ContentUnavailableView(
                    "No PAR set open",
                    systemImage: "doc.badge.gearshape",
                    description: Text("Open a .par2 file to verify and repair, or drop one here.")
                )
            }
        }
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
}
