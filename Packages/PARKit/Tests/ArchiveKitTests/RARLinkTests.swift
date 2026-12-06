import Foundation
import ModernPARCore
import Testing

@testable import ArchiveKit

/// RAR symlink entries that cannot take their own name. A later link whose name an earlier
/// entry uses is kept beside it under a number; a link whose name a folder holds cannot be
/// made at all, and reads as skipped (the run partial, the volumes kept), never as extracted.
struct RARLinkTests {

    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/rar")

    private func extract(_ archive: String) async throws -> (events: [EngineEvent], folder: URL) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("rar-links-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let anchor = folder.appendingPathComponent(archive)
        try FileManager.default.copyItem(
            at: Self.fixtures.appendingPathComponent(archive), to: anchor)
        let route = SessionRoute(
            mode: .extractArchive,
            folderBookmark: try? ScopedAccess.bookmark(for: folder),
            anchorBookmark: try ScopedAccess.bookmark(for: anchor))
        let stream = RARExtractor(trash: .unavailable).extract(
            route, options: ExtractOptions(segmentDisposal: .deletePermanently),
            password: CountingPasswordProvider(nil), conflicts: AutoConflictResolver(.cancel))
        var events: [EngineEvent] = []
        for await event in stream { events.append(event) }
        return (events, folder)
    }

    private func rowStatuses(_ events: [EngineEvent]) -> [FileStatus] {
        var rows: [FileEntry] = []
        var last: [UUID: FileStatus] = [:]
        for event in events {
            switch event {
            case .filesDiscovered(let found): rows += found
            case .fileStatusChanged(let id, let status): last[id] = status
            default: break
            }
        }
        return rows.map { last[$0.id] ?? $0.status }
    }

    private func linkTarget(_ url: URL) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)
    }

    @Test func linksThatShareANameAreKeptSideBySide() async throws {
        let (events, folder) = try await extract("link-twins.rar")
        defer { try? FileManager.default.removeItem(at: folder) }
        guard case .finished(.success(let summary)) = events.last else {
            Issue.record("did not succeed: \(events.suffix(3))")
            return
        }
        #expect(summary.payloadFullyDelivered)
        let out = folder.appendingPathComponent("link-twins")
        #expect(
            try String(contentsOf: out.appendingPathComponent("same"), encoding: .utf8)
                == "a file\n")
        #expect(linkTarget(out.appendingPathComponent("SAME 2")) == "target.txt")
        #expect(linkTarget(out.appendingPathComponent("link")) == "target.txt")
        #expect(linkTarget(out.appendingPathComponent("link 2")) == "target.txt")
        #expect(rowStatuses(events) == [.ok, .ok, .ok, .ok, .ok])
    }

    @Test func aLinkThatCannotBeMadeReadsAsSkipped() async throws {
        let (events, folder) = try await extract("dot-links.rar")
        defer { try? FileManager.default.removeItem(at: folder) }
        guard case .finished(.success(let summary)) = events.last else {
            Issue.record("did not succeed: \(events.suffix(3))")
            return
        }
        #expect(!summary.payloadFullyDelivered)
        #expect(rowStatuses(events) == [.ok, .notInSet, .notInSet, .notInSet, .ok])
        // A partial run keeps the archive, even with permanent deletion chosen.
        #expect(
            FileManager.default.fileExists(
                atPath: folder.appendingPathComponent("dot-links.rar").path))
        let out = folder.appendingPathComponent("dot-links")
        #expect(
            FileManager.default.fileExists(atPath: out.appendingPathComponent("after.txt").path))
    }
}
