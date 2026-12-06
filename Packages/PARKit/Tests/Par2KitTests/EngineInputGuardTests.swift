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
        try await Par2Create.createSet(
            parFile: par, files: [a, empty], blockSize: 4096, recoveryBlockCount: 4)

        let events = try await run(anchor: par)
        #expect(wasRefused(events))
        #expect(!logLines(events).contains("Repair is possible."))
        #expect(!logLines(events).contains { $0.hasPrefix("Target: ") })
    }

    /// A set whose member `link/x.bin` is described ONLY in an extra file the engine reads
    /// packets from (`evil<suffix>`), with `link` a symbolic link out of the set's folder and
    /// x.bin missing, so a repair would write it there. Returns the set and the outside folder.
    private func stageDescriptionOutsideTheSet(suffix: String) async throws -> (
        root: URL, par: URL, outside: URL
    ) {
        let root = try scratch("hidden-desc")
        let folder = root.appendingPathComponent("set")
        let outside = root.appendingPathComponent("outside")
        let link = folder.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: link, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let a = folder.appendingPathComponent("a.bin")
        let x = link.appendingPathComponent("x.bin")
        try random(40_000).write(to: a)
        try random(20_000).write(to: x)
        let par = folder.appendingPathComponent("set.par2")
        try await Par2Create.createSet(
            parFile: par, files: [a, x], blockSize: 4096, recoveryBlockCount: 20)

        var hidden: Par2Surgery.Packet?
        var mainBody: Data?
        try Par2Surgery.rewrite(folder: folder) { packet in
            if packet.type == Par2Surgery.mainType { mainBody = packet.body }
            guard packet.type == Par2Surgery.fileDescType,
                Par2Surgery.fileDesc(packet.body).name == "link/x.bin"
            else { return [packet] }
            hidden = packet
            return []
        }
        let setID = MD5Digest.hash(try #require(mainBody)).bytes
        try Par2Surgery.encode([try #require(hidden)], setID: setID)
            .write(to: folder.appendingPathComponent("evil\(suffix)"))
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        return (root, par, outside)
    }

    @Test(arguments: [".par2.dat", ".PAR2.bin"])
    func aDescriptionTheGuardNeverSawIsNotUsed(suffix: String) async throws {
        let staged = try await stageDescriptionOutsideTheSet(suffix: suffix)
        defer { try? FileManager.default.removeItem(at: staged.root) }

        _ = try await run(anchor: staged.par, repairs: true)
        let written = try FileManager.default.contentsOfDirectory(atPath: staged.outside.path)
        #expect(written.isEmpty, "the repair wrote outside the set's folder: \(written)")
    }

    @Test func extrasLeaveOutEveryFileTheEngineReadsPacketsFrom() throws {
        let dir = try scratch("packet-extras")
        defer { try? FileManager.default.removeItem(at: dir) }
        let names = [
            "set.par2", "data.bin", "x.par2.dat", "set.vol03+04.par2.1", "Y.PAR2.bak",
            "notes.Par2.txt",
        ]
        for name in names { try random(100).write(to: dir.appendingPathComponent(name)) }
        let extras = EngineRunSupport.extraFiles(near: dir.appendingPathComponent("set.par2"))
            .map(\.lastPathComponent)
        // ".Par2" is not the engine's spelling: it scans that file for data like any other.
        #expect(extras == ["data.bin", "notes.Par2.txt"])
    }

    @Test func aSetTheNativeParserCannotReadIsNotHandedToTheEngine() async throws {
        let dir = try scratch("unreadable-set")
        defer { try? FileManager.default.removeItem(at: dir) }
        let par = dir.appendingPathComponent("set.par2")
        try random(4096).write(to: par)

        let events = try await run(anchor: par)
        #expect(wasRefused(events))
        // The engine's first line for any set it opens.
        #expect(!logLines(events).contains { $0.hasPrefix("Loading \"") })
    }

    @Test func aSetTheEngineRefusesShowsTheEnginesReason() async throws {
        // The index file describes b.bin under another name; the volumes keep the real one.
        // The engine refuses the set (patch 17) and says why on its error stream; the window
        // gets that line, not a bare "par2 engine failed".
        let dir = try scratch("engine-reason")
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a.bin")
        let b = dir.appendingPathComponent("b.bin")
        try random(40_000).write(to: a)
        try random(40_000).write(to: b)
        let par = dir.appendingPathComponent("set.par2")
        try await Par2Create.createSet(
            parFile: par, files: [a, b], blockSize: 4096, recoveryBlockCount: 8)
        let packets = try Par2Surgery.read(par)
        let main = try #require(packets.first { $0.type == Par2Surgery.mainType })
        let changed = packets.map { packet -> Par2Surgery.Packet in
            guard packet.type == Par2Surgery.fileDescType,
                Par2Surgery.fileDesc(packet.body).name == "b.bin"
            else { return packet }
            var body = Data(packet.body.prefix(56))
            body.append(Data("c.bin".utf8))
            return Par2Surgery.Packet(type: packet.type, body: body)
        }
        try Par2Surgery.encode(changed, setID: MD5Digest.hash(main.body).bytes).write(to: par)

        let events = try await run(anchor: par)
        guard case .finished(.failure(.engine(_, let message)))? = events.last else {
            Issue.record("expected an engine failure, got \(String(describing: events.last))")
            return
        }
        #expect(message.contains("in two different ways"))
    }

    @Test func anEngineNoticeIsNeverShownAsTheReasonARunFailed() {
        // The engine writes "INFO:" notices to stderr while it builds the file list; a later
        // failure that prints nothing must not show one of them as its reason.
        let (stream, continuation) = AsyncStream<EngineEvent>.makeStream()
        _ = stream
        let bridge = LineBridge(
            parser: TurboOutputParser(fileIDsByName: [:], repairsAutomatically: false),
            continuation: continuation)
        bridge.handle(
            "INFO: Found Windows-style slash in filename.  Changing to UNIX-style slash.",
            isError: true)
        #expect(bridge.lastErrorLine == nil)
        bridge.handle("Could not create /x/a.bin: Illegal byte sequence", isError: true)
        bridge.handle(
            "INFO: Found illegal character in filename.  Changed it to \"%0A\"", isError: true)
        #expect(bridge.lastErrorLine == "Could not create /x/a.bin: Illegal byte sequence")
        continuation.finish()
    }

}
