import Foundation
import ModernPARCore
import Testing

@testable import Par2Kit

/// What the app refuses to hand the engine: input whose names the guards could not vet, or
/// whose printed form could be mistaken for engine output.
struct EngineInputGuardTests {

    private func scratch(_ tag: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(tag)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func random(_ count: Int) -> Data {
        Data((0..<count).map { _ in UInt8.random(in: .min ... .max) })
    }

    private func run(anchor: URL, repairs: Bool = false) async throws -> [EngineEvent] {
        let route = SessionRoute(
            mode: .verifyRepair,
            folderBookmark: try? ScopedAccess.bookmark(for: anchor.deletingLastPathComponent()),
            anchorBookmark: try ScopedAccess.bookmark(for: anchor))
        var events: [EngineEvent] = []
        for await event in EmbeddedEngine(repairsAutomatically: repairs).run(route) {
            events.append(event)
        }
        return events
    }

    private func logLines(_ events: [EngineEvent]) -> [String] {
        events.compactMap { if case .logLine(let line) = $0 { return line } else { return nil } }
    }

    private func wasRefused(_ events: [EngineEvent]) -> Bool {
        if case .finished(.failure(.launchFailed))? = events.last { return true }
        return false
    }

    @Test func aSetWhoseFolderNameHoldsALineBreakIsRefused() async throws {
        // An intact set with an empty member, so the engine would print the member's absolute
        // path in a whole-file match line: the folder name's second line would then read as
        // the engine's own "Repair is possible." and settle rows before the real verdict.
        let root = try scratch("forged-folder")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("x\nRepair is possible.\ny")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let a = folder.appendingPathComponent("a.bin")
        try random(40_000).write(to: a)
        let empty = folder.appendingPathComponent("empty.bin")
        try Data().write(to: empty)
        let par = folder.appendingPathComponent("set.par2")
        try Par2Create.createSet(
            parFile: par, files: [a, empty], blockSize: 4096, recoveryBlockCount: 4)

        let events = try await run(anchor: par)
        #expect(wasRefused(events))
        #expect(!logLines(events).contains("Repair is possible."))
        #expect(!logLines(events).contains { $0.hasPrefix("Target: ") })
    }
}
