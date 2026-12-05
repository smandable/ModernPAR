import Foundation
import Testing

@testable import ModernPARCore

/// The file list's column sorts (v1.2): status grouped by severity, Finder name order, size,
/// blocks needed — and the cache that keeps a live verify from re-sorting on every event.
@MainActor
struct FileListSortTests {
    private static let allStatuses: [FileStatus] = [
        .pending, .checking, .ok, .recoverableMissing, .recoverableCorrupt,
        .unrecoverableMissing, .unrecoverableCorrupt, .recovered, .renamed(from: "old"),
        .notInSet, .possibleError,
    ]

    /// Rows as the session publishes them: in Finder name order.
    private func published(_ rows: [FileEntry]) -> [FileEntry] {
        OperationSession.displaySorted(rows)
    }

    private func names(_ rows: [FileEntry], _ comparator: FileEntryComparator?) -> [String] {
        let order = FileListSort.permutation(of: rows, by: comparator)
        return (order ?? Array(rows.indices)).map { rows[$0].name }
    }

    @Test func statusGroupsPutProblemsFirst() {
        let rank: (FileStatus) -> Int = { FileListSort.statusRank($0) }
        // Damaged or missing for good first …
        #expect(rank(.unrecoverableMissing) == rank(.unrecoverableCorrupt))
        // … then everything that needs or got attention, as one group …
        for status: FileStatus in [
            .recoverableCorrupt, .possibleError, .recovered, .renamed(from: "x"),
        ] {
            #expect(rank(status) == rank(.recoverableMissing), "\(status)")
        }
        #expect(rank(.unrecoverableMissing) < rank(.recoverableMissing))
        // … then intact files, then rows not checked yet, then files outside the set.
        #expect(rank(.recoverableMissing) < rank(.ok))
        #expect(rank(.ok) < rank(.pending))
        #expect(rank(.pending) == rank(.checking))
        #expect(rank(.pending) < rank(.notInSet))
        // Every state has a group.
        #expect(Set(Self.allStatuses.map(rank)) == [0, 1, 2, 3, 4])
    }

    @Test func archiveListingsPutFailedThenSkippedEntriesFirst() {
        // The extractors' statuses: failed, skipped, extracted, being extracted, not reached.
        let rows = published([
            FileEntry(name: "waiting.mkv", status: .pending),
            FileEntry(name: "extracted.nfo", status: .ok),
            FileEntry(name: "skipped-link", status: .notInSet),
            FileEntry(name: "failed.mkv", status: .unrecoverableCorrupt),
            FileEntry(name: "busy.srt", status: .checking),
        ])
        #expect(
            names(rows, FileEntryComparator(.status, kind: .archive))
                == ["failed.mkv", "skipped-link", "extracted.nfo", "busy.srt", "waiting.mkv"])
        // A recovery set keeps files outside the set last.
        #expect(names(rows, FileEntryComparator(.status)).last == "skipped-link")
    }

    @Test func statusSortGroupsBySeverityAndBreaksTiesByName() {
        let rows = published([
            FileEntry(name: "e.r10", status: .ok),
            FileEntry(name: "a.r1", status: .notInSet),
            FileEntry(name: "d.r2", status: .ok),
            FileEntry(name: "c", status: .recovered),
            FileEntry(name: "b", status: .recoverableCorrupt),
            FileEntry(name: "z", status: .unrecoverableMissing),
            FileEntry(name: "y", status: .unrecoverableCorrupt),
            FileEntry(name: "p", status: .pending),
        ])
        #expect(
            names(rows, FileEntryComparator(.status))
                == ["y", "z", "b", "c", "d.r2", "e.r10", "p", "a.r1"])
        // A second click shows exactly the reverse.
        #expect(
            names(rows, FileEntryComparator(.status, order: .reverse))
                == ["a.r1", "p", "e.r10", "d.r2", "c", "b", "z", "y"])
    }

    @Test func nameSortKeepsFinderNumericOrder() {
        let rows = published(
            ["movie.r10", "movie.r2", "Movie.r1", "movie.rar", "movie.r02", "movie.par2"].map {
                FileEntry(name: $0)
            })
        let forward = names(rows, FileEntryComparator(.name))
        #expect(
            forward == [
                "movie.par2", "Movie.r1", "movie.r2", "movie.r02", "movie.r10", "movie.rar",
            ])
        #expect(names(rows, FileEntryComparator(.name, order: .reverse)) == forward.reversed())
        // The name comparator itself agrees with the published order.
        #expect(FileListSort.nameLess("movie.r2", "movie.r10"))
        #expect(!FileListSort.nameLess("movie.r10", "movie.r2"))
        #expect(FileListSort.nameLess("a1", "a01"))
    }

    @Test func noSortKeepsThePublishedOrder() {
        let rows = published([FileEntry(name: "b"), FileEntry(name: "a")])
        #expect(FileListSort.permutation(of: rows, by: nil) == nil)
        #expect(names(rows, nil) == ["a", "b"])
    }

    @Test func sizeSortIsSmallestFirstWithNameTies() {
        let rows = published([
            FileEntry(name: "big", sizeBytes: 9_000_000_000),
            FileEntry(name: "f10", sizeBytes: 10),
            FileEntry(name: "f2", sizeBytes: 10),
            FileEntry(name: "empty", sizeBytes: 0),
        ])
        #expect(names(rows, FileEntryComparator(.size)) == ["empty", "f2", "f10", "big"])
        #expect(
            names(rows, FileEntryComparator(.size, order: .reverse))
                == ["big", "f10", "f2", "empty"])
    }

    @Test func blocksNeededSortPutsFilesNeedingBlocksFirst() {
        let rows = published([
            FileEntry(name: "ok-a", status: .ok),
            FileEntry(name: "needs-3", status: .recoverableCorrupt, blocksNeeded: 3),
            FileEntry(name: "needs-40", status: .unrecoverableMissing, blocksNeeded: 40),
            FileEntry(name: "ok-b", status: .ok),
            FileEntry(name: "needs-3b", status: .recoverableMissing, blocksNeeded: 3),
        ])
        #expect(
            names(rows, FileEntryComparator(.blocksNeeded))
                == ["needs-40", "needs-3", "needs-3b", "ok-a", "ok-b"])
        #expect(
            names(rows, FileEntryComparator(.blocksNeeded, order: .reverse))
                == ["ok-b", "ok-a", "needs-3b", "needs-3", "needs-40"])
    }

    /// The integer fast path and the per-pair comparator are the same ordering.
    @Test func fastPathMatchesTheComparator() {
        // Seeded, so a failure reproduces.
        var generator = SplitMix64(seed: 0x5EED_F11E)
        let statuses = Self.allStatuses
        let raw = (0..<400).map { i in
            FileEntry(
                name: "file\(Int.random(in: 0..<60, using: &generator)).r\(i % 13)",
                sizeBytes: UInt64.random(in: 0..<8, using: &generator),
                status: statuses[Int.random(in: 0..<statuses.count, using: &generator)],
                blocksNeeded: Int.random(in: 0..<3, using: &generator))
        }
        let rows = published(raw)
        for kind in [FileListKind.recoverySet, .archive] {
            for column in FileListColumn.allCases {
                for order in [SortOrder.forward, .reverse] {
                    let comparator = FileEntryComparator(column, order: order, kind: kind)
                    let fast = FileListSort.permutation(of: rows, by: comparator)!.map {
                        rows[$0]
                    }
                    let slow = rows.sorted(using: comparator)
                    // Equal names can tie completely; compare the sort keys, not the row ids.
                    #expect(
                        zip(fast, slow).allSatisfy { comparator.compare($0, $1) == .orderedSame },
                        "\(kind) \(column) \(order)")
                }
            }
        }
    }

    @Test func sorterReusesTheOrderWhileNoSortKeyChanges() {
        var rows = published((0..<50).map { FileEntry(name: "f\($0)", sizeBytes: UInt64(50 - $0)) })
        let sorter = FileListSorter()
        let bySize = FileEntryComparator(.size)

        let first = sorter.arrange(rows, by: bySize)
        #expect(sorter.sortCount == 1)
        #expect(first.first?.name == "f49")

        // A status sweep changes no size: no re-sort, but the rows shown are the new ones.
        for i in rows.indices { rows[i].status = .ok }
        let second = sorter.arrange(rows, by: bySize)
        #expect(sorter.sortCount == 1)
        #expect(second.allSatisfy { $0.status == .ok })
        #expect(second.map(\.id) == first.map(\.id))

        // Under a status sort the same kind of change does re-sort.
        let byStatus = FileEntryComparator(.status)
        _ = sorter.arrange(rows, by: byStatus)
        #expect(sorter.sortCount == 2)
        rows[10].status = .unrecoverableCorrupt
        let resorted = sorter.arrange(rows, by: byStatus)
        #expect(sorter.sortCount == 3)
        #expect(resorted.first?.name == rows[10].name)
        _ = sorter.arrange(rows, by: byStatus)
        #expect(sorter.sortCount == 3)

        // A new roster always re-sorts.
        rows = published((0..<50).map { FileEntry(name: "g\($0)") })
        _ = sorter.arrange(rows, by: byStatus)
        #expect(sorter.sortCount == 4)

        // Back to no sort: the published order, untouched.
        let unsorted = sorter.arrange(rows, by: nil)
        #expect(unsorted.map(\.id) == rows.map(\.id))
    }

    /// PAR2's ceiling is 32 768 files. Prints the timings (the numbers in the v1.2 notes come
    /// from here); the budget is only a tripwire against quadratic behavior, sized for slow
    /// shared CI runners.
    @Test func thirtyTwoThousandRowsSortFast() {
        let statuses = Self.allStatuses
        let raw = (0..<32768).map { i in
            FileEntry(
                name: "movie.part\(i).rar", sizeBytes: UInt64((i * 7919) % 100_000),
                status: statuses[i % statuses.count], blocksNeeded: i % 17 == 0 ? i % 5 : 0)
        }
        let clock = ContinuousClock()
        var rows: [FileEntry] = []
        let publish = clock.measure { rows = published(raw) }
        var report = ["publish (name order) \(publish)"]
        var worst = Duration.zero
        for column in FileListColumn.allCases {
            let comparator = FileEntryComparator(column)
            let elapsed = clock.measure { _ = FileListSort.permutation(of: rows, by: comparator) }
            worst = max(worst, elapsed)
            report.append("\(column) \(elapsed)")
        }

        let sorter = FileListSorter()
        let byStatus = FileEntryComparator(.status)
        _ = sorter.arrange(rows, by: byStatus)
        let unchanged = clock.measure { _ = sorter.arrange(rows, by: byStatus) }
        rows[123].status = .unrecoverableCorrupt
        let changed = clock.measure { _ = sorter.arrange(rows, by: byStatus) }
        report.append("cached check (no key changed) \(unchanged)")
        report.append("status change re-sort \(changed)")
        print("32k file-list sort timings: " + report.joined(separator: "; "))

        #expect(sorter.sortCount == 2)
        #expect(worst < .seconds(10), "\(report)")
        #expect(changed < .seconds(10), "\(report)")
    }
}

/// A small seeded generator (SplitMix64) for reproducible test data.
private struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
