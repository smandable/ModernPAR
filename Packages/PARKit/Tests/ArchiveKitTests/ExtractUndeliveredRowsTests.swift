import Foundation
import ModernPARCore
import Testing

@testable import ArchiveKit

/// Rows only read "Extracted" when the run delivered its output: an extraction unpacks into a
/// staging folder and places it at the end, so a run that ends without placing (a wrong
/// password, a cancel at the conflict prompt, a fatal error) delivered nothing at all.
struct ExtractUndeliveredRowsTests {

    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures")

    struct Run {
        var error: EngineError?
        var placed: URL?
        var rows: [UUID: FileStatus] = [:]
        var names: [UUID: String] = [:]
        /// Rows that read "Extracted" at some point during the run.
        var everExtracted: Set<UUID> = []
        var log: [String] = []

        var succeeded: Bool { error == nil }
        var nothingExtractedLines: Int { log.filter { $0 == "Nothing was extracted." }.count }
        func status(of name: String) -> FileStatus? {
            names.first { $0.value == name }.flatMap { rows[$0.key] }
        }
    }

    private func makeFolder(staging fixtures: [String]) throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("undelivered-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for fixture in fixtures {
            let source = Self.fixtures.appendingPathComponent(fixture)
            try FileManager.default.copyItem(
                at: source, to: folder.appendingPathComponent(source.lastPathComponent))
        }
        return folder
    }

    private func run(
        _ extractor: some ArchiveExtractor, anchor: String, in folder: URL,
        password: String? = nil, keepBroken: Bool = false
    ) async throws -> Run {
        let archive = folder.appendingPathComponent(anchor)
        let route = SessionRoute(
            mode: .extractArchive,
            folderBookmark: try? ScopedAccess.bookmark(for: folder),
            anchorBookmark: try ScopedAccess.bookmark(for: archive))
        var run = Run()
        for await event in extractor.extract(
            route, options: ExtractOptions(keepBrokenFiles: keepBroken),
            password: CountingPasswordProvider(password),
            conflicts: AutoConflictResolver(.cancel))
        {
            switch event {
            case .filesDiscovered(let discovered):
                for row in discovered {
                    run.rows[row.id] = row.status
                    run.names[row.id] = row.name
                }
            case .fileStatusChanged(let id, let status):
                if status == .ok { run.everExtracted.insert(id) }
                run.rows[id] = status
            case .extractionPlaced(let url):
                run.placed = url
            case .logLine(let line):
                run.log.append(line)
            case .finished(.failure(let failure)):
                run.error = failure
            default:
                break
            }
        }
        return run
    }

    /// Everything that read "Extracted" now reads "Not extracted yet"; failed and skipped
    /// rows keep their own status; one line says so.
    private func expectNothingDelivered(_ run: Run) {
        #expect(run.placed == nil)
        #expect(!run.rows.values.contains(.ok))
        #expect(!run.rows.values.contains(.checking))
        for id in run.everExtracted { #expect(run.rows[id] == .pending) }
        #expect(run.nothingExtractedLines == 1)
    }

    // MARK: - Zip

    @Test func aWrongPasswordOnAMixedZipLeavesNothingReadingExtracted() async throws {
        let folder = try makeFolder(staging: ["zip/mixed.zip"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let run = try await run(
            ZipExtractor(), anchor: "mixed.zip", in: folder, password: "wrong-password")
        #expect(run.error == .badPassword)
        #expect(!run.everExtracted.isEmpty, "the unencrypted entry unpacks first")
        expectNothingDelivered(run)
        // The encrypted entry failed; it keeps saying so.
        #expect(run.rows.values.contains(.unrecoverableCorrupt))
    }

    @Test func keepingBrokenFilesKeepsNothingFromAnUndeliveredRun() async throws {
        // "Keep incorrectly expanded files" keeps broken output inside staging; a run that is
        // not placed removes staging, so nothing is left on disk and nothing reads extracted.
        let folder = try makeFolder(staging: ["zip/mixed.zip"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let run = try await run(
            ZipExtractor(), anchor: "mixed.zip", in: folder, password: "wrong-password",
            keepBroken: true)
        #expect(run.error == .badPassword)
        expectNothingDelivered(run)
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(left == ["mixed.zip"])
    }

    @Test func aZipCancelledAtTheConflictPromptLeavesNothingReadingExtracted() async throws {
        let folder = try makeFolder(staging: ["zip/plain.zip"])
        defer { try? FileManager.default.removeItem(at: folder) }
        // A fully successful run ends with every row extracted …
        let first = try await run(ZipExtractor(), anchor: "plain.zip", in: folder)
        #expect(first.succeeded)
        #expect(!first.rows.isEmpty)
        #expect(first.rows.values.allSatisfy { $0 == .ok })
        #expect(first.nothingExtractedLines == 0)
        // … and the same run again, cancelled at the "already exists" prompt, delivers nothing.
        let second = try await run(ZipExtractor(), anchor: "plain.zip", in: folder)
        #expect(second.error == .cancelled)
        #expect(second.everExtracted.count == second.rows.count)
        expectNothingDelivered(second)
    }

    // MARK: - RAR

    @Test func aRARCancelledAtTheConflictPromptLeavesNothingReadingExtracted() async throws {
        let folder = try makeFolder(staging: ["rar/rar3-subdirs.rar"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try await run(RARExtractor(), anchor: "rar3-subdirs.rar", in: folder)
        #expect(first.succeeded)
        #expect(!first.rows.isEmpty)
        #expect(first.rows.values.allSatisfy { $0 == .ok })
        #expect(first.nothingExtractedLines == 0)
        let second = try await run(RARExtractor(), anchor: "rar3-subdirs.rar", in: folder)
        #expect(second.error == .cancelled)
        #expect(second.everExtracted.count == second.rows.count)
        expectNothingDelivered(second)
    }

    @Test func aWrongRARPasswordLeavesNothingReadingExtracted() async throws {
        let folder = try makeFolder(staging: ["rar/rar202-comment-psw.rar"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let run = try await run(
            RARExtractor(), anchor: "rar202-comment-psw.rar", in: folder,
            password: "wrong-password")
        #expect(run.error == .badPassword)
        expectNothingDelivered(run)
    }

    @Test func aWrongPasswordOnAPartlyEncryptedRARLeavesNothingReadingExtracted()
        async throws
    {
        // RAR 3.x: encrypted foo.txt first, unencrypted bar.txt second. UnRAR fails foo.txt
        // and goes on to unpack bar.txt, but a wrong-password run places nothing.
        let folder = try makeFolder(staging: ["rar/rar3-partly-encrypted.rar"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let run = try await run(
            RARExtractor(), anchor: "rar3-partly-encrypted.rar", in: folder,
            password: "wrong-password")
        #expect(run.error == .badPassword)
        #expect(run.status(of: "foo.txt") == .unrecoverableCorrupt)
        let bar = try #require(run.names.first { $0.value == "bar.txt" }?.key)
        #expect(run.everExtracted.contains(bar), "the unencrypted entry unpacked")
        #expect(run.status(of: "bar.txt") == .pending)
        expectNothingDelivered(run)
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: folder.path)
                == ["rar3-partly-encrypted.rar"])
    }

    @Test func thePartlyEncryptedRARExtractsWithItsPassword() async throws {
        let folder = try makeFolder(staging: ["rar/rar3-partly-encrypted.rar"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let run = try await run(
            RARExtractor(), anchor: "rar3-partly-encrypted.rar", in: folder,
            password: "12345678")
        #expect(run.succeeded)
        #expect(Set(run.names.values) == ["foo.txt", "bar.txt"])
        #expect(run.rows.values.allSatisfy { $0 == .ok })
        let placed = try #require(run.placed)
        for name in ["foo", "bar"] {
            let text = try String(
                contentsOf: placed.appendingPathComponent("\(name).txt"), encoding: .utf8)
            #expect(text == "data of \(name).txt\n")
        }
    }

    @Test func aPartlyDamagedRARThatIsPlacedKeepsItsExtractedRows() async throws {
        // Placed with a failure: what was extracted did reach the folder, so it keeps saying so.
        let folder = try makeFolder(staging: ["rar/corrupt-data.rar"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let run = try await run(RARExtractor(), anchor: "corrupt-data.rar", in: folder)
        #expect(run.placed != nil)
        #expect(run.rows.values.contains(.ok))
        #expect(run.rows.values.contains(.unrecoverableCorrupt))
        #expect(run.nothingExtractedLines == 0)
    }
}
