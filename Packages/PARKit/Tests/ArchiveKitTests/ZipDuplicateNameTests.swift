import Foundation
import ModernPARCore
import Testing
import zlib

@testable import ArchiveKit

/// Zip entries that share a name, exactly or but for letter case. Each row keeps its own
/// state (rows are found by entry position, never by name), and a run that could not put
/// every entry on the disk never says it delivered everything.
struct ZipDuplicateNameTests {

    private func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zip-duplicates-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A stored (uncompressed) zip holding `entries` in order.
    private func zip(_ entries: [(name: String, data: Data)]) -> Data {
        func le16(_ v: Int) -> Data { Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)]) }
        func le32(_ v: Int) -> Data { le16(v & 0xFFFF) + le16((v >> 16) & 0xFFFF) }
        var body = Data()
        var directory = Data()
        for entry in entries {
            let name = Data(entry.name.utf8)
            let crc = entry.data.withUnsafeBytes {
                Int(crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count)))
            }
            let offset = body.count
            let common =
                le16(20) + le16(0x0800) + le16(0) + le16(0) + le16(0x21) + le32(crc)
                + le32(entry.data.count) + le32(entry.data.count) + le16(name.count) + le16(0)
            body += le32(0x0403_4b50) + common + name + entry.data
            directory +=
                le32(0x0201_4b50) + le16(20) + common + le16(0) + le16(0) + le16(0) + le32(0)
                + le32(offset) + name
        }
        let end =
            le32(0x0605_4b50) + le16(0) + le16(0) + le16(entries.count) + le16(entries.count)
            + le32(directory.count) + le32(body.count) + le16(0)
        return body + directory + end
    }

    private func extract(_ archive: URL) async throws -> [EngineEvent] {
        let route = SessionRoute(
            mode: .extractArchive,
            folderBookmark: try? ScopedAccess.bookmark(for: archive.deletingLastPathComponent()),
            anchorBookmark: try ScopedAccess.bookmark(for: archive))
        var events: [EngineEvent] = []
        for await event in ZipExtractor(trash: .unavailable).extract(
            route, options: ExtractOptions(), password: CountingPasswordProvider(nil),
            conflicts: AutoConflictResolver(.cancel))
        {
            events.append(event)
        }
        return events
    }

    @Test func entriesSharingOneNameKeepTheirOwnRows() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let archive = folder.appendingPathComponent("twins.zip")
        try zip([
            ("a.txt", Data("first".utf8)), ("a.txt", Data("second".utf8)),
            ("b.txt", Data("other".utf8)),
        ]).write(to: archive)

        let events = try await extract(archive)
        var rows: [FileEntry] = []
        var last: [UUID: FileStatus] = [:]
        for event in events {
            if case .filesDiscovered(let files) = event { rows = files }
            if case .fileStatusChanged(let id, let status) = event { last[id] = status }
        }
        let twins = rows.filter { $0.name == "a.txt" }
        try #require(twins.count == 2)
        #expect(last[twins[0].id] == .ok)
        #expect(last[twins[1].id] == .notInSet)
        #expect(
            try String(
                contentsOf: folder.appendingPathComponent("twins/a.txt"), encoding: .utf8)
                == "first")
    }

    @Test func entriesDifferingOnlyByCaseAreBothDelivered() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let archive = folder.appendingPathComponent("case.zip")
        try zip([("Makefile", Data("upper".utf8)), ("makefile", Data("lower".utf8))])
            .write(to: archive)

        let events = try await extract(archive)
        guard case .finished(.success(let summary)) = events.last else {
            Issue.record("did not succeed: \(events.suffix(3))")
            return
        }
        let out = folder.appendingPathComponent("case")
        let names = try FileManager.default.contentsOfDirectory(atPath: out.path)
        #expect(Set(names) == ["Makefile", "makefile 2"])
        #expect(summary.payloadFullyDelivered)
    }
}
