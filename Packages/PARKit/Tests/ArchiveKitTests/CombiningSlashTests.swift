import Foundation
import ModernPARCore
import Testing

@testable import ArchiveKit

/// A `/` followed by a combining mark (`/` + U+0301) is one Swift character, but the disk and
/// libarchive read it as `/`. Zip and 7z names and link targets are checked the way the disk
/// reads them, so such a name never climbs out of the output, a link target starting with it
/// is absolute, and nothing is written beneath a link's name.
struct CombiningSlashTests {
    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures")

    @Test(arguments: ["zip/combining-slash.zip", "7z/combining-slash.7z"])
    func aSlashBeforeACombiningMarkIsReadAsASlash(_ fixture: String) async throws {
        let archive = (fixture as NSString).lastPathComponent
        // The output's folder sits inside `base`, so anything written one level up shows.
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("combining-slash-\(UUID().uuidString)")
        let folder = base.appendingPathComponent("dest")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let anchor = folder.appendingPathComponent(archive)
        try FileManager.default.copyItem(
            at: Self.fixtures.appendingPathComponent(fixture), to: anchor)
        let route = SessionRoute(
            mode: .extractArchive,
            folderBookmark: try? ScopedAccess.bookmark(for: folder),
            anchorBookmark: try ScopedAccess.bookmark(for: anchor))
        let extractor: any ArchiveExtractor =
            archive.hasSuffix(".zip") ? ZipExtractor() : SevenZipExtractor()
        var events: [EngineEvent] = []
        for await event in extractor.extract(
            route, options: ExtractOptions(segmentDisposal: .leave),
            password: CountingPasswordProvider(nil), conflicts: AutoConflictResolver(.cancel))
        {
            events.append(event)
        }
        guard case .finished(.success(let summary)) = events.last else {
            Issue.record("did not succeed: \(events.suffix(3))")
            return
        }
        #expect(!summary.payloadFullyDelivered)
        let lines = events.compactMap { if case .logLine(let line) = $0 { line } else { nil } }
        #expect(try FileManager.default.contentsOfDirectory(atPath: base.path) == ["dest"])
        let out = folder.appendingPathComponent("combining-slash")
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: out.path).sorted()
                == ["l", "ok.txt", "sub"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path + "/sub") == [])
        #expect(
            try FileManager.default.destinationOfSymbolicLink(atPath: out.path + "/l") == "sub")
        #expect(lines.contains("Refusing entry \"../\u{301}x\" (path escapes the destination)."))
        #expect(lines.contains("Skipped \"abs\" (unsafe link → /\u{301}x)."))
        #expect(lines.contains("Skipped \"l/\u{301}y\" (\"l\" is a file here, not a folder)."))
    }
}
