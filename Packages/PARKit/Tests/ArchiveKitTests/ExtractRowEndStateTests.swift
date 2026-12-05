import Foundation
import ModernPARCore
import Testing

@testable import ArchiveKit

/// Every row an extraction starts also ends: a run that stops partway (a wrong password, a
/// declined prompt) must not leave a file reading "Extracting" after the run is over.
struct ExtractRowEndStateTests {

    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures")

    private func run(
        _ extractor: some ArchiveExtractor, fixture: String, password: String?
    ) async throws -> (error: EngineError?, rows: [UUID: FileStatus], started: Set<UUID>) {
        let source = Self.fixtures.appendingPathComponent(fixture)
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("rowend-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let archive = folder.appendingPathComponent(source.lastPathComponent)
        try FileManager.default.copyItem(at: source, to: archive)
        let route = SessionRoute(
            mode: .extractArchive,
            folderBookmark: try? ScopedAccess.bookmark(for: folder),
            anchorBookmark: try ScopedAccess.bookmark(for: archive))
        var error: EngineError?
        var rows: [UUID: FileStatus] = [:]
        var started: Set<UUID> = []
        for await event in extractor.extract(
            route, options: ExtractOptions(), password: CountingPasswordProvider(password),
            conflicts: AutoConflictResolver(.cancel))
        {
            switch event {
            case .filesDiscovered(let discovered):
                for row in discovered { rows[row.id] = row.status }
            case .fileStatusChanged(let id, let status):
                if status == .checking { started.insert(id) }
                rows[id] = status
            case .finished(.failure(let failure)):
                error = failure
            default:
                break
            }
        }
        return (error, rows, started)
    }

    @Test(arguments: ["zip/zipcrypto.zip", "zip/aes256.zip"])
    func aWrongZipPasswordEndsEveryStartedRowAsFailed(fixture: String) async throws {
        let (error, rows, started) = try await run(
            ZipExtractor(), fixture: fixture, password: "wrong-password")
        #expect(error == .badPassword)
        #expect(!started.isEmpty, "the run should have started an entry")
        for id in started { #expect(rows[id] == .unrecoverableCorrupt) }
        #expect(!rows.values.contains(.checking))
    }

    @Test func aDeclinedZipPasswordLeavesTheRowsNotExtracted() async throws {
        let (error, rows, started) = try await run(
            ZipExtractor(), fixture: "zip/zipcrypto.zip", password: nil)
        #expect(error == .passwordNeeded)
        for id in started { #expect(rows[id] == .pending) }
        #expect(!rows.values.contains(.checking))
    }

    @Test(arguments: ["rar/rar5-psw.rar", "rar/rar202-comment-psw.rar"])
    func aWrongRARPasswordEndsNoRowAsExtracting(fixture: String) async throws {
        let (error, rows, started) = try await run(
            RARExtractor(), fixture: fixture, password: "wrong-password")
        #expect(error == .badPassword)
        for id in started { #expect(rows[id] != .ok) }
        #expect(!rows.values.contains(.checking))
    }

    @Test func aDeclinedRARPasswordLeavesTheRowsNotExtracted() async throws {
        let (error, rows, started) = try await run(
            RARExtractor(), fixture: "rar/rar5-psw.rar", password: nil)
        #expect(error == .passwordNeeded)
        for id in started { #expect(rows[id] == .pending) }
        #expect(!rows.values.contains(.checking))
    }
}
