import Foundation
import ModernPARCore
import Testing

@testable import ArchiveKit

/// RAR entries whose names a Mac disk treats as one (letter case, Unicode form, a folder
/// where a file of that name already is). UnRAR replaces whatever stands in an entry's way,
/// so each entry's place in staging is planned before anything is written: an earlier entry
/// keeps its name, a later twin is saved beside it under a number no entry uses, and a folder
/// that would land on a file is renamed with everything in it. Fixtures from
/// `Fixtures/rar/make-handbuilt-rar5.py`.
struct RARTwinNameTests {

    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/rar")

    static let nfc = "caf\u{E9}.txt"
    static let nfd = "cafe\u{301}.txt"

    private func extract(
        _ archive: String, rules: DiskNameRules = .caseBlind
    ) async throws -> (events: [EngineEvent], folder: URL) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("rar-twins-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let anchor = folder.appendingPathComponent(archive)
        try FileManager.default.copyItem(
            at: Self.fixtures.appendingPathComponent(archive), to: anchor)
        let route = SessionRoute(
            mode: .extractArchive,
            folderBookmark: try? ScopedAccess.bookmark(for: folder),
            anchorBookmark: try ScopedAccess.bookmark(for: anchor))
        let stream = RARExtractor(trash: .unavailable, nameRules: { _ in rules }).extract(
            route, options: ExtractOptions(), password: CountingPasswordProvider(nil),
            conflicts: AutoConflictResolver(.cancel))
        var events: [EngineEvent] = []
        for await event in stream { events.append(event) }
        return (events, folder)
    }

    private func summary(_ events: [EngineEvent]) -> OperationSummary? {
        if case .finished(.success(let summary)) = events.last { return summary }
        return nil
    }

    private func rowStatuses(_ events: [EngineEvent]) -> [(name: String, status: FileStatus)] {
        var rows: [FileEntry] = []
        var last: [UUID: FileStatus] = [:]
        for event in events {
            switch event {
            case .filesDiscovered(let found): rows += found
            case .fileStatusChanged(let id, let status): last[id] = status
            default: break
            }
        }
        return rows.map { ($0.name, last[$0.id] ?? $0.status) }
    }

    private func names(in folder: URL) -> Set<String> {
        let found = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return Set(found.map { $0.precomposedStringWithCanonicalMapping })
    }

    private func text(_ url: URL) -> String? {
        try? String(contentsOf: url, encoding: .utf8)
    }

    @Test func twinsAreKeptSideBySideAndNothingIsReplaced() async throws {
        let (events, folder) = try await extract("case-twins.rar")
        defer { try? FileManager.default.removeItem(at: folder) }
        let summary = try #require(self.summary(events), "did not succeed: \(events.suffix(3))")
        // Every entry reached the disk under some name: nothing was lost.
        #expect(summary.payloadFullyDelivered)
        let out = folder.appendingPathComponent("case-twins")

        #expect(text(out.appendingPathComponent("Readme.txt")) == "first readme\n")
        #expect(text(out.appendingPathComponent("README 2.txt")) == "second readme\n")
        #expect(text(out.appendingPathComponent(Self.nfc)) == "nfc\n")
        #expect(text(out.appendingPathComponent("caf\u{E9} 2.txt")) == "nfd\n")
        #expect(text(out.appendingPathComponent("notes")) == "notes file\n")
        #expect(text(out.appendingPathComponent("NOTES 2/inner.txt")) == "inner\n")
        #expect(text(out.appendingPathComponent("logs")) == "logs file\n")
        #expect(text(out.appendingPathComponent("LOGS 2/a.txt")) == "a\n")
        #expect(text(out.appendingPathComponent("Docs/x.txt")) == "x\n")
        #expect(text(out.appendingPathComponent("docs 2")) == "docs file\n")
        #expect(text(out.appendingPathComponent("a.txt")) == "a lower\n")
        #expect(text(out.appendingPathComponent("A 2.txt")) == "real A 2\n")
        #expect(text(out.appendingPathComponent("A 3.txt")) == "A upper\n")
        #expect(
            names(in: out)
                == [
                    "Readme.txt", "README 2.txt", Self.nfc, "caf\u{E9} 2.txt", "notes", "NOTES 2",
                    "logs", "LOGS 2", "Docs", "docs 2", "a.txt", "A 2.txt", "A 3.txt",
                ])

        let statuses = rowStatuses(events)
        #expect(statuses.count == 13)
        #expect(statuses.allSatisfy { $0.status == .ok }, "got \(statuses)")

        let lines = events.compactMap { if case .logLine(let line) = $0 { line } else { nil } }
        let renames = lines.filter { $0.hasPrefix("Saved ") }
        #expect(renames.contains { $0.contains("\"README.txt\" as \"README 2.txt\"") })
        #expect(renames.contains { $0.contains("\"A.txt\" as \"A 3.txt\"") })
        #expect(renames.contains { $0.contains("\"NOTES\" as \"NOTES 2\"") })
        #expect(!lines.contains { $0.hasPrefix("Skipped") })
    }

    /// Names with `.` or empty parts inside are the names the disk reads them as: each is
    /// planned where it really lands, so none replaces an earlier entry, a symlink included.
    @Test func namesWithDotOrEmptyPartsNeverReplaceAnEarlierEntry() async throws {
        let (events, folder) = try await extract("dot-names.rar")
        defer { try? FileManager.default.removeItem(at: folder) }
        let summary = try #require(self.summary(events), "did not succeed: \(events.suffix(3))")
        #expect(summary.payloadFullyDelivered)
        let out = folder.appendingPathComponent("dot-names")

        #expect(text(out.appendingPathComponent("a/b")) == "first b\n")
        #expect(text(out.appendingPathComponent("a/b 2")) == "second b\n")
        #expect(text(out.appendingPathComponent("dir/x")) == "first x\n")
        #expect(text(out.appendingPathComponent("dir/X 2")) == "second x\n")
        #expect(text(out.appendingPathComponent("x/y 2")) == "dotted y 2\n")
        #expect(text(out.appendingPathComponent("x/y")) == "y\n")
        #expect(text(out.appendingPathComponent("x/Y 3")) == "Y\n")
        #expect(text(out.appendingPathComponent("e/f")) == "first f\n")
        #expect(text(out.appendingPathComponent("e/f 2")) == "second f\n")
        #expect(text(out.appendingPathComponent("s/t")) == "real t\n")
        #expect(
            try FileManager.default.destinationOfSymbolicLink(
                atPath: out.appendingPathComponent("s/t 2").path) == "../a/b")
        #expect(names(in: out) == ["a", "dir", "x", "e", "s"])
        #expect(names(in: out.appendingPathComponent("x")) == ["y 2", "y", "Y 3"])

        let statuses = rowStatuses(events)
        #expect(statuses.count == 11)
        #expect(statuses.allSatisfy { $0.status == .ok }, "got \(statuses)")
    }

    // MARK: - The plan alone

    /// The entries the plan writes somewhere other than the path they name.
    private func plan(_ entries: [(String, Bool)]) -> [Int: String] {
        moved(
            RAROutputPlan.plan(entries.map { RAROutputPlan.Entry(path: $0.0, isDirectory: $0.1) }),
            entries.map(\.0))
    }

    private func moved(_ plan: RAROutputPlan.Plan, _ paths: [String]) -> [Int: String] {
        // Byte for byte: Swift's == calls the two Unicode forms equal.
        plan.paths.filter { !$0.value.utf8.elementsEqual(paths[$0.key].utf8) }
    }

    @Test func thePlanMovesOnlyWhatWouldLandOnSomethingElse() {
        #expect(plan([("a/b.txt", false), ("a", true), ("c.txt", false)]).isEmpty)
        #expect(plan([("Makefile", false), ("makefile", false)]) == [1: "makefile 2"])
        #expect(plan([(Self.nfc, false), (Self.nfd, false)]) == [1: "cafe\u{301} 2.txt"])
        // A folder onto a file takes its contents along, however the archive spells it.
        #expect(
            plan([("x", false), ("X/1", false), ("x/2", false), ("X", true)])
                == [1: "X 2/1", 2: "X 2/2", 3: "X 2"])
        // Exact duplicates are kept too: the second gets a number.
        #expect(plan([("d.txt", false), ("d.txt", false)]) == [1: "d 2.txt"])
        // Each rename is reported once, by the first entry that needs it.
        let nested = RAROutputPlan.plan([
            .init(path: "a", isDirectory: false), .init(path: "A/b", isDirectory: false),
            .init(path: "A/B/c", isDirectory: false),
        ])
        #expect(moved(nested, ["a", "A/b", "A/B/c"]) == [1: "A 2/b", 2: "A 2/B 2/c"])
        #expect(nested.notes.mapValues(\.count) == [1: 1, 2: 1])
        // A number a real entry uses is passed over, folders included.
        #expect(
            plan([("b.txt", false), ("B.txt", false), ("B 2.txt/in", false)])
                == [1: "B 3.txt"])
        // Every entry with a place is listed, so the engine never picks one; an entry that
        // names no place is not.
        let all = RAROutputPlan.plan([
            .init(path: "a", isDirectory: false), .init(path: nil, isDirectory: false),
            .init(path: "d", isDirectory: true),
        ])
        #expect(all.paths == [0: "a", 2: "d"])
    }

    @Test func dotAndEmptyPartsAreReadTheWayTheDiskReadsThem() {
        // `a/./b` and `a//b` are the file `a/b`: a twin of it, not a new name.
        #expect(plan([("a/b", false), ("a/./b", false)]) == [1: "a/b 2"])
        #expect(plan([("e/f", false), ("e//f", false)]) == [1: "e/f 2"])
        #expect(plan([("dir/x", false), ("DIR/./X", false)]) == [1: "dir/X 2"])
        // A number such a name uses is a real name, so a renamed twin passes it over.
        #expect(
            plan([("x/./y 2", false), ("x/y", false), ("x/Y", false)])
                == [0: "x/y 2", 2: "x/Y 3"])
    }

    /// On a case-sensitive disk only the Unicode form makes two names one.
    @Test func aCaseSensitiveDiskKeepsCaseTwinsUnderTheirOwnNames() {
        func moves(_ entries: [(String, Bool)]) -> [Int: String] {
            moved(
                RAROutputPlan.plan(
                    entries.map { RAROutputPlan.Entry(path: $0.0, isDirectory: $0.1) },
                    rules: .init(caseSensitive: true)),
                entries.map(\.0))
        }
        #expect(moves([("Makefile", false), ("makefile", false)]).isEmpty)
        #expect(moves([("x", false), ("X/1", false)]).isEmpty)
        #expect(moves([(Self.nfc, false), (Self.nfd, false)]) == [1: "cafe\u{301} 2.txt"])
        let notes = RAROutputPlan.plan(
            [.init(path: Self.nfc, isDirectory: false), .init(path: Self.nfd, isDirectory: false)],
            rules: .init(caseSensitive: true)
        ).notes
        #expect(
            notes[1]?.first?.hasSuffix(
                "(names that differ only in Unicode form are the same name on this disk).") == true)
        // A link to a case twin reaches it there.
        let linked = RAROutputPlan.plan(
            [
                .init(path: "a", isDirectory: false), .init(path: "A", isDirectory: false),
                .init(path: "s", isDirectory: false, link: .init(.symlink, target: "A")),
            ], rules: .init(caseSensitive: true))
        #expect(linked.withheld.isEmpty)
    }

    /// Letter case tells names apart only where a local disk of a format that can do so says
    /// it does; a network share's word for it is not taken.
    @Test func onlyALocalMacDiskIsTakenAtItsWordAboutLetterCase() {
        func rules(_ format: String, local: Bool, says: Bool) -> Bool {
            DiskNameRules.rules(format: format, isLocal: local, reportsCaseSensitive: says)
                .caseSensitive
        }
        #expect(rules("apfs", local: true, says: true))
        #expect(rules("hfs", local: true, says: true))
        #expect(!rules("apfs", local: true, says: false))
        #expect(!rules("smbfs", local: false, says: true))
        #expect(!rules("nfs", local: false, says: true))
        #expect(!rules("apfs", local: false, says: true))
        #expect(!rules("exfat", local: true, says: true))
        #expect(!rules("msdos", local: true, says: true))
        // The test runs' own disk can be read.
        _ = DiskNameRules.of(FileManager.default.temporaryDirectory)
    }

    /// Mac OS Extended passes over zero-width and direction characters when it compares
    /// names, so names that differ only by them are twins on every disk.
    @Test func invisibleFormattingCharactersDoNotTellNamesApart() {
        for scalar in [
            "\u{200B}", "\u{200F}", "\u{202A}", "\u{202E}", "\u{206A}", "\u{206F}", "\u{FEFF}",
        ] {
            let twin = "a\(scalar)b.txt"
            for caseSensitive in [false, true] {
                let plan = RAROutputPlan.plan(
                    [
                        .init(path: "ab.txt", isDirectory: false),
                        .init(path: twin, isDirectory: false),
                    ],
                    rules: .init(caseSensitive: caseSensitive))
                #expect(
                    plan.paths[1] == "a\(scalar)b 2.txt", "\(scalar.unicodeScalars.first!.value)")
            }
            // A link naming the twin reaches the other name, so it is not made.
            let linked = RAROutputPlan.plan([
                .init(path: "ab.txt", isDirectory: false), .init(path: twin, isDirectory: false),
                .init(path: "s", isDirectory: false, link: .init(.symlink, target: twin)),
            ])
            #expect(Set(linked.withheld.keys) == [2])
        }
        #expect(!RAROutputPlan.ignoredByMacOSExtended("\u{2010}"))
        #expect(!RAROutputPlan.ignoredByMacOSExtended("\u{2029}"))
        #expect(!RAROutputPlan.ignoredByMacOSExtended("\u{2070}"))
    }

    /// On a disk that may refuse names a Windows disk does not allow (a network share, or a
    /// format the Mac's own drivers do not handle), such names are written with `_` in place
    /// of what is not allowed, every entry still arrives, and none takes a name the archive
    /// itself uses. The Mac's own disks keep the names as they are.
    @Test func namesADiskMayRefuseAreWrittenSoTheyArrive() async throws {
        let safe = DiskNameRules(caseSensitive: false, windowsSafeNames: true)
        let (events, folder) = try await extract("unusable-names.rar", rules: safe)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(summary(events)?.payloadFullyDelivered == true)
        let out = folder.appendingPathComponent("unusable-names")
        func text(_ name: String) -> String? {
            try? String(contentsOf: out.appendingPathComponent(name), encoding: .utf8)
        }
        #expect(text("q_.txt") == "real q_\n")
        #expect(text("q_ 2.txt") == "question\n")
        #expect(text("c_d.txt") == "colon\n")
        #expect(text("dq_.txt") == "quote\n")
        #expect(text("ctl_.txt") == "control\n")
        #expect(text("dot_") == "dot\n")
        #expect(text("sp_") == "space\n")
        #expect(text("fold_/f.txt") == "in folder\n")
        #expect(text("fold_ 2/g.txt") == "in dotted folder\n")
        #expect(
            names(in: out)
                == [
                    "q_.txt", "q_ 2.txt", "c_d.txt", "dq_.txt", "ctl_.txt", "dot_", "sp_", "fold_",
                    "fold_ 2",
                ])
        #expect(rowStatuses(events).allSatisfy { $0.status == .ok })
        let lines = events.compactMap { if case .logLine(let line) = $0 { line } else { nil } }
        #expect(
            lines.contains(
                "Saved \"q?.txt\" as \"q_ 2.txt\": that name is not allowed on this disk."))
        #expect(
            lines.contains("Saved \"fold.\" as \"fold_ 2\": that name is not allowed on this disk.")
        )

        let (kept, other) = try await extract("unusable-names.rar")
        defer { try? FileManager.default.removeItem(at: other) }
        #expect(summary(kept)?.payloadFullyDelivered == true)
        #expect(
            names(in: other.appendingPathComponent("unusable-names"))
                == [
                    "q_.txt", "q?.txt", "c:d.txt", "dq\".txt", "ctl\u{1}.txt", "dot.", "sp ",
                    "fold?", "fold.",
                ])
    }

    /// Which disks get Windows-safe names, and how a name is made safe.
    @Test func windowsSafeNamesFollowTheEnginesOwnFallback() {
        func safe(_ format: String, local: Bool) -> Bool {
            DiskNameRules.rules(format: format, isLocal: local, reportsCaseSensitive: false)
                .windowsSafeNames
        }
        #expect(!safe("apfs", local: true))
        #expect(!safe("hfs", local: true))
        #expect(!safe("exfat", local: true))
        #expect(!safe("msdos", local: true))
        #expect(safe("smbfs", local: false))
        #expect(safe("nfs", local: false))
        #expect(safe("ntfs", local: true))
        #expect(safe("apfs", local: false))
        #expect(DiskNameRules.windowsSafe("q?*<>|\":\\.txt") == "q________.txt")
        #expect(DiskNameRules.windowsSafe("a\u{1}b\tc") == "a_b_c")
        #expect(DiskNameRules.windowsSafe("dot.") == "dot_")
        #expect(DiskNameRules.windowsSafe("sp ") == "sp_")
        #expect(DiskNameRules.windowsSafe("...") == ".._")
        #expect(DiskNameRules.windowsSafe(".hidden") == ".hidden")
        #expect(DiskNameRules.windowsSafe("caf\u{E9}") == "caf\u{E9}")
    }

    @Test func enginePathsFollowUnRARsOwnRewriting() {
        #expect(RAROutputPlan.enginePath(for: "a/b.txt") == "a/b.txt")
        #expect(RAROutputPlan.enginePath(for: "./a") == "a")
        #expect(RAROutputPlan.enginePath(for: "../../a") == "a")
        #expect(RAROutputPlan.enginePath(for: "/etc/passwd") == "etc/passwd")
        #expect(RAROutputPlan.enginePath(for: "x/../y/z") == "y/z")
        #expect(RAROutputPlan.enginePath(for: "//server/share/f") == "f")
        #expect(RAROutputPlan.enginePath(for: ".hidden") == ".hidden")
        #expect(RAROutputPlan.enginePath(for: "...x") == "...x")
        #expect(RAROutputPlan.enginePath(for: "a/./b") == "a/b")
        #expect(RAROutputPlan.enginePath(for: "a//b/") == "a/b")
        #expect(RAROutputPlan.enginePath(for: "a/./") == "a")
        #expect(RAROutputPlan.enginePath(for: "x/..") == nil)
        #expect(RAROutputPlan.enginePath(for: "..") == nil)
        #expect(RAROutputPlan.enginePath(for: ".") == nil)
        #expect(RAROutputPlan.enginePath(for: "C:x") == "C:x")
    }
}
