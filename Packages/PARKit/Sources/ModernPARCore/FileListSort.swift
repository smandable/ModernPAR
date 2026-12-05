import Foundation

/// The file list's sortable columns. (ROADMAP v1.2 "sortable columns")
public enum FileListColumn: String, Sendable, Hashable, CaseIterable {
    case status
    case name
    case size
    case blocksNeeded
}

/// What a click on a file-list column header sorts by. `.forward` is the first click and
/// shows the most useful end first: problems first for Status, Finder name order for Name
/// (`.r2` before `.r10`), smallest first for Size, and files needing blocks (most first) for
/// Blocks needed. A second click flips to `.reverse`, which is exactly the forward order
/// backwards. Ties break by Finder name order.
///
/// The table hands these to `FileListSort.permutation`, which sorts on precomputed integer
/// keys; `compare` is the same ordering spelled out per pair, for `sorted(using:)` callers
/// and the tests that pin the two together.
public struct FileEntryComparator: SortComparator, Hashable, Sendable {
    public var column: FileListColumn
    public var order: SortOrder
    /// What the list holds; it decides the Status column's grouping.
    public var kind: FileListKind

    public init(
        _ column: FileListColumn, order: SortOrder = .forward,
        kind: FileListKind = .recoverySet
    ) {
        self.column = column
        self.order = order
        self.kind = kind
    }

    public func compare(_ lhs: FileEntry, _ rhs: FileEntry) -> ComparisonResult {
        let forward = Self.forwardCompare(lhs, rhs, by: column, kind: kind)
        guard order == .reverse else { return forward }
        switch forward {
        case .orderedAscending: return .orderedDescending
        case .orderedDescending: return .orderedAscending
        case .orderedSame: return .orderedSame
        }
    }

    private static func forwardCompare(
        _ lhs: FileEntry, _ rhs: FileEntry, by column: FileListColumn, kind: FileListKind
    ) -> ComparisonResult {
        let a = FileListSort.primaryKey(of: lhs, for: column, kind: kind)
        let b = FileListSort.primaryKey(of: rhs, for: column, kind: kind)
        if a != b { return a < b ? .orderedAscending : .orderedDescending }
        if FileListSort.nameLess(lhs.name, rhs.name) { return .orderedAscending }
        if FileListSort.nameLess(rhs.name, lhs.name) { return .orderedDescending }
        return .orderedSame
    }
}

/// Orderings for the verify window's file list.
public enum FileListSort {
    /// Severity groups for the Status column, problems first: files that are damaged or
    /// missing for good, then files that need (or got) attention — recoverable, possibly
    /// damaged, recovered, renamed — then intact files, then rows not checked yet, then
    /// files that are not part of the recovery set.
    public static func statusRank(_ status: FileStatus) -> Int {
        switch status {
        case .unrecoverableMissing, .unrecoverableCorrupt:
            return 0
        case .recoverableMissing, .recoverableCorrupt, .possibleError, .recovered, .renamed:
            return 1
        case .ok:
            return 2
        case .pending, .checking:
            return 3
        case .notInSet:
            return 4
        }
    }

    /// Status groups for a list of `kind`. An archive listing puts entries that failed to
    /// extract first, then skipped ones, then extracted ones, then those not reached yet. A
    /// checksum list puts damaged and missing files first, then files it could not read or
    /// would not follow, then correct ones, then those not checked yet.
    public static func statusRank(_ status: FileStatus, in kind: FileListKind) -> Int {
        switch kind {
        case .recoverySet: return statusRank(status)
        case .archive: return archiveStatusRank(status)
        case .checksumList: return checksumStatusRank(status)
        }
    }

    private static func archiveStatusRank(_ status: FileStatus) -> Int {
        switch status {
        case .unrecoverableMissing, .unrecoverableCorrupt:
            return 0
        case .notInSet, .recoverableMissing, .recoverableCorrupt, .possibleError, .recovered,
            .renamed:
            return 1
        case .ok:
            return 2
        case .pending, .checking:
            return 3
        }
    }

    private static func checksumStatusRank(_ status: FileStatus) -> Int {
        switch status {
        case .unrecoverableCorrupt, .unrecoverableMissing:
            return 0
        case .possibleError, .notInSet, .recoverableMissing, .recoverableCorrupt, .recovered,
            .renamed:
            return 1
        case .ok:
            return 2
        case .pending, .checking:
            return 3
        }
    }

    /// Finder-style name order: case-insensitive, digit runs compared by value
    /// (`movie.r2` before `movie.r10`). The same comparison that orders the list before any
    /// header is clicked.
    public static func nameLess(_ a: String, _ b: String) -> Bool {
        OperationSession.numericAwareLess(OperationSession.SortKey(a), OperationSession.SortKey(b))
    }

    /// The forward primary key: smaller sorts first. Name has none — rows arrive in name order.
    static func primaryKey(
        of entry: FileEntry, for column: FileListColumn, kind: FileListKind = .recoverySet
    ) -> UInt64 {
        switch column {
        case .status: return UInt64(statusRank(entry.status, in: kind))
        case .name: return 0
        case .size: return entry.sizeBytes
        case .blocksNeeded:
            // Most blocks first; a file needing none sorts after every file that needs some.
            return UInt64.max - UInt64(max(0, entry.blocksNeeded))
        }
    }

    /// The display order of `rows` under `comparator`, as indices into `rows`; nil means the
    /// rows' own order.
    ///
    /// `rows` must already be in Finder name order — the order `OperationSession.rows` is
    /// published in — so a row's position doubles as its name rank. That keeps every sort
    /// down to integer comparisons, which matters at PAR2's 32 768-file ceiling: comparing
    /// names in the sort itself costs tens of milliseconds there, on every status change.
    public static func permutation(
        of rows: [FileEntry], by comparator: FileEntryComparator?
    ) -> [Int]? {
        guard let comparator else { return nil }
        var indices: [Int]
        if comparator.column == .name {
            indices = Array(rows.indices)
        } else {
            var keyed = rows.indices.map {
                (
                    key: primaryKey(of: rows[$0], for: comparator.column, kind: comparator.kind),
                    index: $0
                )
            }
            keyed.sort { $0.key != $1.key ? $0.key < $1.key : $0.index < $1.index }
            indices = keyed.map(\.index)
        }
        if comparator.order == .reverse { indices.reverse() }
        return indices
    }
}

/// Keeps the file list's sorted order between view updates, so a progress event that does
/// not change any sort key costs one linear check instead of a re-sort. During a verify the
/// list is redrawn many times a second; only a Status (or Blocks needed) sort sees its keys
/// change, and only then does it re-sort.
@MainActor
public final class FileListSorter {
    private var comparator: FileEntryComparator?
    private var ids: [UUID] = []
    private var keys: [UInt64] = []
    private var cached: [Int]?
    /// How many times the order was actually recomputed — for tests and measurements.
    public private(set) var sortCount = 0

    public init() {}

    /// `rows` (in name order, as `permutation` requires) arranged under `comparator`.
    public func arrange(_ rows: [FileEntry], by comparator: FileEntryComparator?) -> SortedRows {
        guard let comparator else {
            self.comparator = nil
            cached = nil
            return SortedRows(base: rows, order: nil)
        }
        if comparator == self.comparator, !needsResort(rows, comparator: comparator) {
            return SortedRows(base: rows, order: cached)
        }
        self.comparator = comparator
        ids = rows.map(\.id)
        keys = rows.map {
            FileListSort.primaryKey(of: $0, for: comparator.column, kind: comparator.kind)
        }
        cached = FileListSort.permutation(of: rows, by: comparator)
        sortCount += 1
        return SortedRows(base: rows, order: cached)
    }

    private func needsResort(_ rows: [FileEntry], comparator: FileEntryComparator) -> Bool {
        guard rows.count == ids.count else { return true }
        let column = comparator.column
        for i in rows.indices {
            if rows[i].id != ids[i] { return true }
            if column != .name,
                FileListSort.primaryKey(of: rows[i], for: column, kind: comparator.kind) != keys[i]
            {
                return true
            }
        }
        return false
    }
}

/// The rows in display order, without copying them: a view over the published rows through
/// a permutation (or straight through when no sort is chosen).
public struct SortedRows: RandomAccessCollection, Sendable {
    public let base: [FileEntry]
    let order: [Int]?

    public init(base: [FileEntry], order: [Int]?) {
        self.base = base
        self.order = order
    }

    public var startIndex: Int { 0 }
    public var endIndex: Int { order?.count ?? base.count }
    public subscript(position: Int) -> FileEntry {
        base[order?[position] ?? position]
    }
}
