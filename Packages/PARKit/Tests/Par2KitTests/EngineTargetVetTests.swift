import Foundation
import ModernPARCore
import Par2Cxx
import Testing

@testable import Par2Kit

/// The member-path guard vets the paths the ENGINE will use (vendor patch 18), not only the
/// names the native parser read. Each set here reads safely to the native parser but not to
/// the engine, and each goes through the real engine with real recovery data.
struct EngineTargetVetTests {

    private func scratch(_ tag: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(tag)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func random(_ count: Int) -> Data {
        Data((0..<count).map { _ in UInt8.random(in: .min ... .max) })
    }

    private func run(anchor: URL, repairs: Bool = true) async throws -> [EngineEvent] {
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

    /// The reason the run was refused with, if it was.
    private func refusal(_ events: [EngineEvent]) -> String? {
        if case .finished(.failure(.launchFailed(let reason)))? = events.last { return reason }
        return nil
    }

    private func logLines(_ events: [EngineEvent]) -> [String] {
        events.compactMap { if case .logLine(let line) = $0 { return line } else { return nil } }
    }

    private func contents(_ folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    /// A FileDesc body with its name replaced by `name` (File ID and hashes kept).
    private func renamed(_ body: Data, to name: Data) -> Data {
        var out = Data(body.prefix(56))
        out.append(name)
        return out
    }

    /// Each packet of a .par2 file, whole (header and set ID included).
    private func rawPackets(_ url: URL) throws -> [Data] {
        let data = try Data(contentsOf: url)
        var packets: [Data] = []
        var offset = data.startIndex
        while offset + 64 <= data.endIndex {
            let length = data[offset + 8..<offset + 16].enumerated()
                .reduce(0) { $0 | (Int($1.element) << (8 * $1.offset)) }
            packets.append(Data(data[offset..<offset + length]))
            offset += length
        }
        return packets
    }

    private func par2Files(in folder: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "par2" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    // MARK: - (a) a NUL inside a name

    @Test func aNameCutShortAtANulIsVettedAsTheEngineReadsIt() async throws {
        // The native parser reads `sub/..` NUL `AA` as a plain name ("sub/..%00AA"); the engine
        // cuts it at the NUL and would use `sub/..`, the set's own folder, for a missing file.
        let root = try scratch("nul-dotdot")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("set")
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        let a = folder.appendingPathComponent("a.bin")
        let b = folder.appendingPathComponent("b.bin")
        try random(40_000).write(to: a)
        try random(20_000).write(to: b)
        let par = folder.appendingPathComponent("set.par2")
        try await Par2Create.createSet(
            parFile: par, files: [a, b], blockSize: 4096, recoveryBlockCount: 20)
        try Par2Surgery.rewrite(folder: folder) { packet in
            guard packet.type == Par2Surgery.fileDescType,
                Par2Surgery.fileDesc(packet.body).name == "b.bin"
            else { return [packet] }
            return [
                Par2Surgery.Packet(
                    type: packet.type, body: renamed(packet.body, to: Data("sub/..\0AA".utf8)))
            ]
        }
        try FileManager.default.removeItem(at: b)
        let before = try contents(folder)

        let events = try await run(anchor: par)
        let reason = try #require(refusal(events))
        #expect(reason.contains("“sub/..”"))
        #expect(logLines(events).contains("[err] \(reason)"))
        #expect(try contents(folder) == before)
        #expect(try contents(folder.appendingPathComponent("sub")).isEmpty)
    }

    @Test func aNulNameLeadingToADanglingLinkIsRefused() async throws {
        // `dl` NUL `X` is a plain missing file to the native parser; the engine would use `dl`,
        // a dangling symbolic link out of the set's folder.
        let root = try scratch("nul-dangling")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("set")
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let a = folder.appendingPathComponent("a.bin")
        let d = folder.appendingPathComponent("d.bin")
        try random(40_000).write(to: a)
        try random(20_000).write(to: d)
        let par = folder.appendingPathComponent("set.par2")
        try await Par2Create.createSet(
            parFile: par, files: [a, d], blockSize: 4096, recoveryBlockCount: 20)
        try Par2Surgery.rewrite(folder: folder) { packet in
            guard packet.type == Par2Surgery.fileDescType,
                Par2Surgery.fileDesc(packet.body).name == "d.bin"
            else { return [packet] }
            return [
                Par2Surgery.Packet(
                    type: packet.type, body: renamed(packet.body, to: Data("dl\0X".utf8)))
            ]
        }
        try FileManager.default.removeItem(at: d)
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("dl"),
            withDestinationURL: outside.appendingPathComponent("target"))

        let events = try await run(anchor: par)
        let reason = try #require(refusal(events))
        #expect(reason.contains("“dl”") && reason.contains("symbolic link"))
        #expect(try contents(outside).isEmpty)
    }

    @Test func twoNulNamesThatReachOneFileAreRefused() async throws {
        // Two spellings of one name (precomposed and decomposed "é"), each followed by a NUL and
        // a different tail: distinct to the native parser, one file to the engine on any macOS
        // volume. A repair would move the intact member aside as a "damaged" copy of the other.
        let root = try scratch("nul-collision")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("set")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let first = folder.appendingPathComponent("first.bin")
        let second = folder.appendingPathComponent("second.bin")
        let firstData = random(40_000)
        try firstData.write(to: first)
        try random(20_000).write(to: second)
        let par = folder.appendingPathComponent("set.par2")
        try await Par2Create.createSet(
            parFile: par, files: [first, second], blockSize: 4096, recoveryBlockCount: 20)
        let composed = "\u{E9}.bin"
        let decomposed = "e\u{301}.bin"
        try Par2Surgery.rewrite(folder: folder) { packet in
            guard packet.type == Par2Surgery.fileDescType else { return [packet] }
            switch Par2Surgery.fileDesc(packet.body).name {
            case "first.bin":
                return [
                    Par2Surgery.Packet(
                        type: packet.type,
                        body: renamed(packet.body, to: Data("\(composed)\0x".utf8)))
                ]
            case "second.bin":
                return [
                    Par2Surgery.Packet(
                        type: packet.type,
                        body: renamed(packet.body, to: Data("\(decomposed)\0y".utf8)))
                ]
            default:
                return [packet]
            }
        }
        try FileManager.default.removeItem(at: second)
        let member = folder.appendingPathComponent(composed)
        try FileManager.default.moveItem(at: first, to: member)

        let events = try await run(anchor: par)
        let reason = try #require(refusal(events))
        #expect(reason.contains("same file"))
        #expect(try Data(contentsOf: member) == firstData)
        #expect(!(try contents(folder)).contains { $0.hasSuffix(".1") })
    }

    // MARK: - (b) the engine's set is not the native parser's

    @Test func theSetTheEngineChoosesIsTheOneVetted() async throws {
        // The anchor starts with one packet of set B, then holds all of set A, then the rest of
        // B. The engine takes B (the first packet's set ID), whose one member `link/x.bin` leads
        // through a symbolic link out of the folder; the native parser now takes B the same way
        // (it used to take A, the first Main whose set ID was anywhere in the anchor, and only
        // the engine's own target vet caught the difference).
        let root = try scratch("other-set")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("set")
        let other = root.appendingPathComponent("other")
        let outside = root.appendingPathComponent("outside")
        for dir in [folder, other.appendingPathComponent("link"), outside] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let a = folder.appendingPathComponent("a.bin")
        let b = folder.appendingPathComponent("b.bin")
        let x = other.appendingPathComponent("link/x.bin")
        try random(40_000).write(to: a)
        try random(20_000).write(to: b)
        try random(20_000).write(to: x)
        let par = folder.appendingPathComponent("set.par2")
        try await Par2Create.createSet(
            parFile: par, files: [a, b], blockSize: 4096, recoveryBlockCount: 4)
        try await Par2Create.createSet(
            parFile: other.appendingPathComponent("b.par2"), files: [x], blockSize: 4096,
            recoveryBlockCount: 10)

        let setB = try par2Files(in: other).flatMap(rawPackets)
        let leadIndex = try #require(
            setB.firstIndex { $0[48..<64] != Par2Surgery.mainType })
        var anchor = setB[leadIndex]
        for packet in try rawPackets(par) { anchor.append(packet) }
        for (index, packet) in setB.enumerated() where index != leadIndex { anchor.append(packet) }
        try anchor.write(to: par)
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("link"), withDestinationURL: outside)

        let set = try Par2Parser.loadSet(anchor: par)
        #expect(EngineRunSupport.targetNames(for: set) == ["link/x.bin"])

        let events = try await run(anchor: par)
        let reason = try #require(refusal(events))
        #expect(reason.contains("“link/x.bin”") && reason.contains("symbolic link"))
        #expect(try contents(outside).isEmpty)
    }

    @Test func aSetSwappedInAfterTheParseIsRefusedByTheVet() async throws {
        // The app reads set A (a.bin, b.bin) and paints it; just before the engine starts,
        // the anchor is replaced by set B, whose one member is a plain name in the folder that
        // A never had. Nothing about B's path is unsafe: only the vet's comparison with the
        // set the app read can tell that the engine is about to repair a different set.
        let root = try scratch("swapped-set")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("set")
        let other = root.appendingPathComponent("other")
        for dir in [folder, other] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let a = folder.appendingPathComponent("a.bin")
        let b = folder.appendingPathComponent("b.bin")
        let c = other.appendingPathComponent("c.bin")
        try random(40_000).write(to: a)
        try random(20_000).write(to: b)
        try random(20_000).write(to: c)
        let par = folder.appendingPathComponent("set.par2")
        try await Par2Create.createSet(
            parFile: par, files: [a, b], blockSize: 4096, recoveryBlockCount: 4)
        try await Par2Create.createSet(
            parFile: other.appendingPathComponent("c.par2"), files: [c], blockSize: 4096,
            recoveryBlockCount: 10)
        let setB = try par2Files(in: other).reduce(into: Data()) {
            $0.append(try Data(contentsOf: $1))
        }
        let before = try contents(folder)

        let route = SessionRoute(
            mode: .verifyRepair,
            folderBookmark: try ScopedAccess.bookmark(for: folder),
            anchorBookmark: try ScopedAccess.bookmark(for: par))
        let engine = EmbeddedEngine(
            repairsAutomatically: true, threadLimit: EngineThreadLimit(threadCount: 0),
            shimCallObserver: { _ in try? setB.write(to: par) })
        var events: [EngineEvent] = []
        for await event in engine.run(route) { events.append(event) }

        // The roster painted was A's...
        let painted = events.compactMap {
            if case .filesDiscovered(let files) = $0 { files.map(\.name) } else { nil }
        }
        #expect(painted.first?.sorted() == ["a.bin", "b.bin"])
        // ...and the engine, holding B, was stopped by the vet before it made c.bin.
        let reason = try #require(refusal(events))
        #expect(reason.contains("disagree about which files belong to the set"))
        #expect(try contents(folder) == before)
    }

    // MARK: - (c) the engine's description is not the native parser's

    @Test func theDescriptionTheEngineChoosesIsTheOneVetted() async throws {
        // x.bin's description is in `a.par2` (safe) and in a volume (`link/x.bin`). The native
        // parser reads the anchor, then every .par2 in name order, first description winning;
        // the engine reads the anchor and `set.*.par2` only, so it uses the hostile one.
        let root = try scratch("other-desc")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("set")
        let outside = root.appendingPathComponent("outside")
        for dir in [folder, outside] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let a = folder.appendingPathComponent("a.bin")
        let x = folder.appendingPathComponent("x.bin")
        try random(40_000).write(to: a)
        try random(20_000).write(to: x)
        let par = folder.appendingPathComponent("set.par2")
        try await Par2Create.createSet(
            parFile: par, files: [a, x], blockSize: 4096, recoveryBlockCount: 20)

        var description: Par2Surgery.Packet?
        var mainBody: Data?
        try Par2Surgery.rewrite(folder: folder) { packet in
            if packet.type == Par2Surgery.mainType { mainBody = packet.body }
            guard packet.type == Par2Surgery.fileDescType,
                Par2Surgery.fileDesc(packet.body).name == "x.bin"
            else { return [packet] }
            description = packet
            return []
        }
        let safe = try #require(description)
        let setID = MD5Digest.hash(try #require(mainBody)).bytes
        try Par2Surgery.encode([safe], setID: setID)
            .write(to: folder.appendingPathComponent("a.par2"))
        let volume = try #require(
            try par2Files(in: folder).first { $0.lastPathComponent.hasPrefix("set.vol") })
        let hostile = Par2Surgery.Packet(
            type: safe.type, body: renamed(safe.body, to: Data("link/x.bin".utf8)))
        try Par2Surgery.encode(try Par2Surgery.read(volume) + [hostile], setID: setID)
            .write(to: volume)
        try FileManager.default.removeItem(at: x)
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("link"), withDestinationURL: outside)

        let set = try Par2Parser.loadSet(anchor: par)
        #expect(EngineRunSupport.targetNames(for: set).sorted() == ["a.bin", "x.bin"])

        let events = try await run(anchor: par)
        let reason = try #require(refusal(events))
        #expect(reason.contains("“link/x.bin”") && reason.contains("symbolic link"))
        #expect(try contents(outside).isEmpty)
    }

    // MARK: - (d) a description from a file the native parser never reads

    @Test func aDescriptionFromAnExtraFileIsVettedByTheEngineHook() async throws {
        // The item-1 shape, straight through the shim with the extra file the app no longer
        // passes: the hook alone must stop the engine from using `link/x.bin`.
        let root = try scratch("hook-extra")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("set")
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("link"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let a = folder.appendingPathComponent("a.bin")
        let x = folder.appendingPathComponent("link/x.bin")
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
        let extra = folder.appendingPathComponent("evil.par2.dat")
        try Par2Surgery.encode([try #require(hidden)], setID: setID).write(to: extra)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("link"))
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("link"), withDestinationURL: outside)

        let expected = EngineRunSupport.targetNames(for: try Par2Parser.loadSet(anchor: par))
        #expect(expected == ["a.bin"])
        let vet = TargetVet(anchor: par, expected: expected)
        let result: Par2ShimResult = await withCheckedContinuation { done in
            DispatchQueue.global().async {
                let path = strdup(extra.path)
                defer { free(path) }
                var extras: [UnsafePointer<CChar>?] = [UnsafePointer(path)]
                let context = Unmanaged.passUnretained(vet).toOpaque()
                done.resume(
                    returning: extras.withUnsafeMutableBufferPointer { buffer in
                        par2shim_repair_vetted(
                            par.path, nil, buffer.baseAddress, 1, 0, 0, 1, nil, nil, nil, nil,
                            TargetVet.callback, context)
                    })
            }
        }
        #expect(result == PAR2SHIM_REFUSED)
        let reason = try #require(vet.refusal)
        #expect(reason.contains("“link/x.bin”") && reason.contains("symbolic link"))
        #expect(try contents(outside).isEmpty)
    }

    // MARK: - The vet itself

    @Test func theVetRefusesPathsItCannotPlaceInTheSetsFolder() throws {
        let anchor = URL(fileURLWithPath: "/nonexistent-vet-root/set/set.par2")
        let base = "/nonexistent-vet-root/set/"
        func problem(_ basePath: String, _ paths: [String?], _ expected: [String]) -> String? {
            EngineRunSupport.engineTargetProblem(
                anchor: anchor, basePath: Array(basePath.utf8),
                paths: paths.map { $0.map { Array($0.utf8) } }, expected: expected)
        }
        #expect(problem(base, [base + "a.bin", base + "s/b.bin"], ["s/b.bin", "a.bin"]) == nil)
        #expect(problem("/elsewhere/", ["/elsewhere/a.bin"], ["a.bin"]) != nil)
        #expect(problem(base, [nil], ["a.bin"]) != nil)
        #expect(problem(base, ["/nonexistent-vet-root/a.bin"], ["a.bin"]) != nil)
        #expect(problem(base, [base + "a.bin"], ["b.bin"])?.contains("disagree") == true)
        #expect(problem(base, [base + "a.bin"], ["a.bin", "b.bin"]) == nil)
    }

    @Test func aFileOnlyTheAppCanSeeDescribedDoesNotStopTheRun() async throws {
        // b.bin's description survives only in `backup.par2`, a name the engine never reads
        // (it reads the anchor and `set.*.par2`). The engine holds one target fewer than the
        // roster, which is honest, so the run goes ahead with b.bin unknown to the engine.
        let dir = try scratch("fewer-targets")
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a.bin")
        let b = dir.appendingPathComponent("b.bin")
        try random(40_000).write(to: a)
        try random(20_000).write(to: b)
        let par = dir.appendingPathComponent("set.par2")
        try await Par2Create.createSet(
            parFile: par, files: [a, b], blockSize: 4096, recoveryBlockCount: 8)
        var description: Par2Surgery.Packet?
        var mainBody: Data?
        try Par2Surgery.rewrite(folder: dir) { packet in
            if packet.type == Par2Surgery.mainType { mainBody = packet.body }
            guard packet.type == Par2Surgery.fileDescType,
                Par2Surgery.fileDesc(packet.body).name == "b.bin"
            else { return [packet] }
            description = packet
            return []
        }
        let setID = MD5Digest.hash(try #require(mainBody)).bytes
        try Par2Surgery.encode([try #require(description)], setID: setID)
            .write(to: dir.appendingPathComponent("backup.par2"))
        let set = try Par2Parser.loadSet(anchor: par)
        #expect(EngineRunSupport.targetNames(for: set).sorted() == ["a.bin", "b.bin"])

        let events = try await run(anchor: par, repairs: false)
        #expect(refusal(events) == nil)
        #expect(logLines(events).contains("Target: \"a.bin\" - found."))
        #expect(!logLines(events).contains { $0.hasPrefix("Target: \"b.bin\"") })
    }

    // MARK: - Names that are not UTF-8

    /// The ANSI-code-page spelling of "café.mkv" that QuickPar-era creators write.
    private let latin1Name: [UInt8] = Array("caf".utf8) + [0xE9] + Array(".mkv".utf8)

    @Test func aMemberNamedInLatin1VerifiesAsItDidBefore() async throws {
        // The set names `caf\xE9.mkv`; the file sits on disk as "café.mkv" (APFS can't store
        // the raw byte). Before the vet: the engine reports its target missing (its raw name
        // can't exist), the ASCII member verifies, and verify ends "Repair is possible." with
        // one file still missing; the café row is left as it was painted. Nothing is unsafe in
        // that, so the vet must not refuse it.
        let dir = try scratch("latin1-member")
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a.bin")
        let cafe = dir.appendingPathComponent("caf\u{E9}.mkv")
        try random(40_000).write(to: a)
        try random(30_000).write(to: cafe)
        let par = dir.appendingPathComponent("set.par2")
        try await Par2Create.createSet(
            parFile: par, files: [a, cafe], blockSize: 4096, recoveryBlockCount: 8)
        try Par2Surgery.rewrite(folder: dir) { packet in
            guard packet.type == Par2Surgery.fileDescType,
                Par2Surgery.fileDesc(packet.body).name.hasPrefix("caf")
            else { return [packet] }
            return [
                Par2Surgery.Packet(
                    type: packet.type, body: renamed(packet.body, to: Data(latin1Name)))
            ]
        }
        let set = try Par2Parser.loadSet(anchor: par)
        let aID = try #require(set.descriptions.values.first { $0.asciiName == "a.bin" }).fileID
        let cafeID = try #require(
            set.descriptions.values.first { $0.asciiName == "caf\u{E9}.mkv" }
        ).fileID

        let events = try await run(anchor: par, repairs: false)
        #expect(refusal(events) == nil)
        guard case .finished(.success(let summary))? = events.last else {
            Issue.record("expected a finished verify, got \(String(describing: events.last))")
            return
        }
        #expect(summary.stillMissing == 1)
        let statuses = events.compactMap { event -> DocStatus? in
            if case .docStatusChanged(let status) = event { return status } else { return nil }
        }
        #expect(statuses.last == .repairNeeded)
        let rows = events.compactMap { event -> (UUID, FileStatus)? in
            if case .fileStatusChanged(let id, let status) = event { return (id, status) }
            return nil
        }
        #expect(rows.contains { $0.0 == aID.uuid && $0.1 == .ok })
        #expect(!rows.contains { $0.0 == cafeID.uuid })
        #expect(logLines(events).contains("Repair is possible."))
        #expect(try contents(dir).contains("caf\u{E9}.mkv"))
    }

    @Test func aLatin1NameIsComparedAsTheParserSpellsIt() throws {
        let dir = try scratch("latin1-vet")
        defer { try? FileManager.default.removeItem(at: dir) }
        let anchor = dir.appendingPathComponent("set.par2")
        let base = Array((dir.path + "/").utf8)
        #expect(EngineRunSupport.engineName(decoding: latin1Name) == "caf\u{E9}.mkv")
        #expect(
            EngineRunSupport.engineTargetProblem(
                anchor: anchor, basePath: base, paths: [base + latin1Name],
                expected: ["caf\u{E9}.mkv"]) == nil)
    }

    @Test func aPathThatIsNotUTF8IsWalkedByteForByte() throws {
        // What the walk sees on a volume that stores raw bytes (HFS+, FAT): there a raw-byte
        // symbolic link exists under that name and the decoded spelling finds nothing. APFS
        // can't hold one, so the walk is exercised here on the engine's bytes directly.
        let root = try scratch("raw-walk")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("set")
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("lnk"), withDestinationURL: outside)
        try random(10).write(to: folder.appendingPathComponent("one.bin"))
        try FileManager.default.linkItem(
            at: folder.appendingPathComponent("one.bin"),
            to: folder.appendingPathComponent("two.bin"))
        let base = Array((folder.path + "/").utf8)
        func problem(_ relative: String, among others: [String] = []) -> String? {
            EngineRunSupport.rawPathProblem(
                [(Array(relative.utf8), relative)],
                among: ([relative] + others).map { base + Array($0.utf8) }, folder: base)
        }
        #expect(problem("lnk/x.bin")?.contains("symbolic link") == true)
        #expect(problem("one.bin", among: ["two.bin"])?.contains("same file") == true)
        #expect(problem("plain/x.bin", among: ["one.bin"]) == nil)
    }

}
