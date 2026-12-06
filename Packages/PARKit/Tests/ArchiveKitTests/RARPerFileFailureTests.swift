import CUnrar
import Foundation
import ModernPARCore
import Testing

@testable import ArchiveKit

/// One RAR entry that cannot be written (here a name longer than a Mac file name may be) is
/// that entry's failure, not the run's: the entries around it are still delivered, the run
/// reads as failed, and the archive is kept.
struct RARPerFileFailureTests {

    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/rar")

    private func extract(
        _ archive: String, disposal: SegmentDisposal = .deletePermanently
    ) async throws -> (events: [EngineEvent], folder: URL) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("rar-per-file-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let anchor = folder.appendingPathComponent(archive)
        try FileManager.default.copyItem(
            at: Self.fixtures.appendingPathComponent(archive), to: anchor)
        let route = SessionRoute(
            mode: .extractArchive,
            folderBookmark: try? ScopedAccess.bookmark(for: folder),
            anchorBookmark: try ScopedAccess.bookmark(for: anchor))
        let stream = RARExtractor(trash: .unavailable).extract(
            route, options: ExtractOptions(segmentDisposal: disposal),
            password: CountingPasswordProvider(nil), conflicts: AutoConflictResolver(.cancel))
        var events: [EngineEvent] = []
        for await event in stream { events.append(event) }
        return (events, folder)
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

    @Test func anEntryThatCannotBeCreatedFailsAloneAndTheRestIsDelivered() async throws {
        let (events, folder) = try await extract("long-name.rar")
        defer { try? FileManager.default.removeItem(at: folder) }

        guard case .finished(.failure(let error)) = events.last else {
            Issue.record("expected a failed run, got \(events.suffix(3))")
            return
        }
        guard case .engine(let code, _) = error else {
            Issue.record("expected an engine error, got \(error)")
            return
        }
        #expect(code == Int32(UNRARSHIM_CREATE_ERROR.rawValue))

        let out = folder.appendingPathComponent("long-name")
        #expect(
            FileManager.default.fileExists(atPath: out.appendingPathComponent("first.txt").path))
        #expect(FileManager.default.fileExists(atPath: out.appendingPathComponent("last.txt").path))
        #expect(
            rowStatuses(events).map(\.status) == [.ok, .unrecoverableCorrupt, .ok],
            "got \(rowStatuses(events))")
        // A failed run never disposes of the archive.
        #expect(
            FileManager.default.fileExists(
                atPath: folder.appendingPathComponent("long-name.rar").path))
        let lines = events.compactMap { if case .logLine(let line) = $0 { line } else { nil } }
        #expect(lines.contains { $0.hasPrefix("Could not create \"nnnn") })
    }

    // MARK: - Runs that stop part-way

    /// Like zip and 7z, a RAR that stops being readable part-way keeps the files finished
    /// before that point: the cut-off file fails its checksum and is not delivered, and the
    /// run reads as failed. (A missing later volume stops the run before anything is
    /// extracted, as a 7z split missing a piece does: the listing has to read every volume.)
    @Test func aTruncatedArchiveKeepsTheFilesFinishedBeforeTheCut() async throws {
        let (events, folder) = try await extract("truncated.rar")
        defer { try? FileManager.default.removeItem(at: folder) }
        guard case .finished(.failure(.engine(let code, _))) = events.last else {
            Issue.record("expected a failed run, got \(events.suffix(3))")
            return
        }
        #expect(code == Int32(UNRARSHIM_BAD_DATA.rawValue))
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        #expect(Set(names) == ["truncated.rar", "stest1.txt"], "got \(names)")
        #expect(rowStatuses(events).map(\.status) == [.ok, .unrecoverableCorrupt])
    }

    /// The "extracted N of M" count is of files: folder entries are not counted.
    @Test func theExtractedCountCountsFilesOnly() async throws {
        let (events, folder) = try await extract("corrupt-middle.rar")
        defer { try? FileManager.default.removeItem(at: folder) }
        let lines = events.compactMap { if case .logLine(let line) = $0 { line } else { nil } }
        #expect(lines.contains("Extracted 3 of 4 file(s); 1 failed."), "got \(lines)")
    }
}
