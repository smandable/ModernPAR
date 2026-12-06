import Foundation
import ModernPARCore
import Testing

@testable import ArchiveKit

/// Entry names that differ only in letter case or Unicode form are one name on a Mac disk.
/// In staging, a later twin must neither replace an earlier file nor remove one standing where
/// a folder has to go. Same fixture tree for zip and 7z (see each Fixtures README).
///
/// Unicode-form twins never reach the engine as two names: libarchive on macOS hands every
/// name over in NFD, so the two café.txt entries arrive byte-identical and the second is a
/// duplicate (skipped, reported, the run partial) rather than a sibling.
struct TwinNameTests {

    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures")

    static let nfc = "caf\u{E9}.txt"
    static let nfd = "cafe\u{301}.txt"

    private func extract(_ archive: String) async throws -> (events: [EngineEvent], folder: URL) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("twins-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let isZip = archive.hasSuffix(".zip")
        let anchor = folder.appendingPathComponent(archive)
        try FileManager.default.copyItem(
            at: Self.fixtures.appendingPathComponent(isZip ? "zip" : "7z")
                .appendingPathComponent(archive),
            to: anchor)
        let route = SessionRoute(
            mode: .extractArchive,
            folderBookmark: try? ScopedAccess.bookmark(for: folder),
            anchorBookmark: try ScopedAccess.bookmark(for: anchor))
        let extractor: any ArchiveExtractor = isZip ? ZipExtractor() : SevenZipExtractor()
        let stream = extractor.extract(
            route, options: ExtractOptions(), password: CountingPasswordProvider("unused"),
            conflicts: AutoConflictResolver(.cancel))
        var events: [EngineEvent] = []
        for await event in stream { events.append(event) }
        return (events, folder)
    }

    /// Every file row in list order with its last status (rows can share a name).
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

    @Test(arguments: ["case-twins.7z", "case-twins.zip"])
    func twinsAreKeptSideBySideAndNothingIsReplaced(archive: String) async throws {
        let (events, folder) = try await extract(archive)
        defer { try? FileManager.default.removeItem(at: folder) }
        guard
            case .success(let summary)? = events.last.flatMap({
                event -> Result<OperationSummary, EngineError>? in
                if case .finished(let result) = event { return result } else { return nil }
            })
        else {
            Issue.record("did not succeed: \(events.suffix(3))")
            return
        }
        // NOTES/inner.txt could not be placed: partial, not complete.
        #expect(!summary.payloadFullyDelivered)
        let out = folder.appendingPathComponent("case-twins")

        // Every earlier file keeps its own content; each later twin is saved beside it.
        #expect(text(out.appendingPathComponent("Readme.txt")) == "first readme\n")
        #expect(text(out.appendingPathComponent("README 2.txt")) == "second readme\n")
        #expect(text(out.appendingPathComponent(Self.nfc)) == "nfc\n")
        #expect(text(out.appendingPathComponent("notes")) == "notes file\n")
        #expect(text(out.appendingPathComponent("Docs/x.txt")) == "x\n")
        #expect(text(out.appendingPathComponent("docs 2")) == "docs file\n")
        #expect(
            names(in: out)
                == Set(
                    ["Readme.txt", "README 2.txt", Self.nfc, "notes", "Docs", "docs 2"]))

        // Rows: everything delivered except the file whose folder is taken by a file.
        let statuses = rowStatuses(events)
        let expected: [String: FileStatus] = [
            "Readme.txt": .ok, "README.txt": .ok, "notes": .ok, "NOTES/inner.txt": .notInSet,
            "Docs/x.txt": .ok, "docs": .ok,
        ]
        for (name, status) in expected {
            #expect(
                statuses.filter { $0.name == name }.map(\.status) == [status], "row \(name)")
        }
        let cafes = statuses.filter {
            $0.name.unicodeScalars.elementsEqual(Self.nfc.unicodeScalars)
                || $0.name.unicodeScalars.elementsEqual(Self.nfd.unicodeScalars)
        }
        #expect(cafes.map(\.status) == [.ok, .notInSet], "got \(cafes)")

        let lines = events.compactMap { if case .logLine(let line) = $0 { line } else { nil } }
        #expect(lines.contains { $0.contains("README 2.txt") })
        #expect(lines.contains { $0.contains("caf") && $0.contains("duplicate entry name") })
        #expect(lines.contains { $0.contains("NOTES/inner.txt") && $0.hasPrefix("Skipped") })
    }

    /// A renamed twin must not take a name a later real entry uses: `A.txt` (twin of
    /// `a.txt`) cannot become `A 2.txt` when the archive also holds a file `A 2.txt`, nor
    /// `B.txt` become `B 2.txt` when a folder `B 2.txt/` comes later.
    @Test(arguments: ["rename-clash.7z", "rename-clash.zip"])
    func aRenamedTwinNeverTakesALaterEntrysName(archive: String) async throws {
        let (events, folder) = try await extract(archive)
        defer { try? FileManager.default.removeItem(at: folder) }
        guard
            case .success(let summary)? = events.last.flatMap({
                event -> Result<OperationSummary, EngineError>? in
                if case .finished(let result) = event { return result } else { return nil }
            })
        else {
            Issue.record("did not succeed: \(events.suffix(3))")
            return
        }
        // Every entry delivered; renaming a twin is not a loss.
        #expect(summary.payloadFullyDelivered)
        let out = folder.appendingPathComponent("rename-clash")
        #expect(text(out.appendingPathComponent("a.txt")) == "a lower\n")
        #expect(text(out.appendingPathComponent("A 2.txt")) == "real A 2\n")
        #expect(text(out.appendingPathComponent("A 3.txt")) == "A upper\n")
        #expect(text(out.appendingPathComponent("b.txt")) == "b lower\n")
        #expect(text(out.appendingPathComponent("B 2.txt/inner.txt")) == "inner\n")
        #expect(text(out.appendingPathComponent("B 3.txt")) == "B upper\n")
        #expect(
            names(in: out) == ["a.txt", "A 2.txt", "A 3.txt", "b.txt", "B 2.txt", "B 3.txt"])

        let statuses = rowStatuses(events)
        #expect(statuses.count == 6)
        #expect(statuses.allSatisfy { $0.status == .ok }, "got \(statuses)")

        let lines = events.compactMap { if case .logLine(let line) = $0 { line } else { nil } }
        let renames = lines.filter { $0.hasPrefix("Saved ") }
        #expect(renames.count == 2, "got \(renames)")
        #expect(renames.contains { $0.contains("\"A.txt\" as \"A 3.txt\"") })
        #expect(renames.contains { $0.contains("\"B.txt\" as \"B 3.txt\"") })
        #expect(!lines.contains { $0.hasPrefix("Skipped") })
    }
}
