import Foundation
import Par2Kit
import Testing

@testable import ModernPARCore

/// The engine reads the set again before every run, and a set with the empty-file checksum
/// defect is only ever verified there, whatever the route asks for: the session's own check
/// uses the set as it was when the window opened, and other callers have none.
@MainActor
struct EngineEmptyFileDefectGuardTests {

    private static let fixtures = EmptyFileDefectTests.fixtureDir

    private func stage(_ files: [(from: String, name: String)]) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("emptyshift-engine-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for file in files {
            try FileManager.default.copyItem(
                at: Self.fixtures.appendingPathComponent(file.from),
                to: dir.appendingPathComponent(file.name))
        }
        return dir
    }

    /// Every file of the affected set.
    private func affectedFiles() throws -> [(from: String, name: String)] {
        try FileManager.default.contentsOfDirectory(
            atPath: Self.fixtures.appendingPathComponent("affected").path
        ).sorted().map { ("affected/\($0)", $0) }
    }

    private func dataFiles(in dir: URL) throws -> [String: Data] {
        var out: [String: Data] = [:]
        for name in ["a.bin", "b.bin", "empty-ae7"] {
            out[name] = try Data(contentsOf: dir.appendingPathComponent(name))
        }
        return out
    }

    private func names(in dir: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
    }

    @Test func aRepairRouteEndsAsTheSetDoesAtOpen() async throws {
        let dir = try stage(try affectedFiles())
        defer { try? FileManager.default.removeItem(at: dir) }
        let before = try dataFiles(in: dir)
        let anchor = dir.appendingPathComponent("data.par2")

        let route = SessionRoute(
            mode: .verifyRepair, anchorBookmark: try ScopedAccess.bookmark(for: anchor),
            autoRepair: true)
        var events: [EngineEvent] = []
        for await event in EmbeddedEngine(repairsAutomatically: true).run(route) {
            events.append(event)
        }

        #expect(try dataFiles(in: dir) == before)
        #expect(!(try names(in: dir)).contains { $0.hasSuffix(".1") })
        let explanation = try #require(
            Par2Parser.loadSet(anchor: anchor).emptyFileDefect?.explanation)
        #expect(
            events.contains {
                if case .logLine(let line) = $0 { line == explanation } else { false }
            })
        #expect(
            events.contains {
                if case .emptyFileDefectFound(let found) = $0 {
                    found.explanation == explanation
                } else {
                    false
                }
            })
        // The engine never ran: no verdict on the shifted checksums, which would call intact
        // files damaged. The run ends with the status a window gives this set at open.
        let statuses = events.compactMap {
            if case .docStatusChanged(let status) = $0 { status } else { nil }
        }
        #expect(statuses.last == .unreliableChecksums)
        #expect(!statuses.contains(.repairNeeded))
        #expect(!statuses.contains(.checking))
    }

    @Test func aVerifyRouteStillVerifiesAndReportsTheDefect() async throws {
        let dir = try stage(try affectedFiles())
        defer { try? FileManager.default.removeItem(at: dir) }
        let anchor = dir.appendingPathComponent("data.par2")

        let route = SessionRoute(
            mode: .verifyRepair, anchorBookmark: try ScopedAccess.bookmark(for: anchor),
            autoRepair: false)
        var events: [EngineEvent] = []
        for await event in EmbeddedEngine().run(route) { events.append(event) }

        #expect(
            events.contains {
                if case .emptyFileDefectFound = $0 { true } else { false }
            })
        #expect(
            events.contains {
                if case .docStatusChanged(.repairNeeded) = $0 { true } else { false }
            })
    }

    @Test func aSetThatTurnsDefectiveAfterTheWindowOpenedIsNotRepaired() async throws {
        // The window opens a sound index over the files; before Repair is pressed, the index
        // is replaced by one with the defect.
        var files = try affectedFiles().filter { !$0.name.hasSuffix(".par2") }
        files.append(("fixed/data.par2", "data.par2"))
        let dir = try stage(files)
        defer { try? FileManager.default.removeItem(at: dir) }
        let before = try dataFiles(in: dir)

        let session = OperationSession()
        session.open(dir.appendingPathComponent("data.par2"))
        for _ in 0..<9600 where session.isBusy { try await Task.sleep(for: .milliseconds(25)) }
        #expect(session.emptyFileDefect == nil)
        let listed = session.rows.map(\.name)
        #expect(!listed.isEmpty)

        for file in try affectedFiles() where file.name.hasSuffix(".par2") {
            let url = dir.appendingPathComponent(file.name)
            try? FileManager.default.removeItem(at: url)
            try FileManager.default.copyItem(
                at: Self.fixtures.appendingPathComponent(file.from), to: url)
        }
        session.requestVerify(using: EmbeddedEngine(), autoRepair: true)
        for _ in 0..<9600 where session.isBusy { try await Task.sleep(for: .milliseconds(25)) }
        #expect(!session.isBusy)

        #expect(try dataFiles(in: dir) == before)
        #expect(!(try names(in: dir)).contains { $0.hasSuffix(".1") })
        // And the window now shows what it shows for a set found defective at open: the
        // banner (keyed on the defect), no Repair, and the same status.
        #expect(session.emptyFileDefect != nil)
        #expect(session.docStatus == .unreliableChecksums)
        #expect(session.lastError == nil)
        // The file list still shows the set's files, as it does when the defect is found at
        // open, not the empty list the stopped run's start left.
        #expect(session.rows.map(\.name) == listed)
    }
}
