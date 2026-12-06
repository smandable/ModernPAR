import Foundation
import ModernPARCore
import Testing

@testable import Par2Kit

/// A crafted `.par2` naming paths that reach outside the set's folder, driven through the real
/// in-process engine with real recovery data: nothing may be read or written outside the root.
///
/// The sets are made by the engine and then renamed member by member (`Par2SetRenamer`), so
/// every packet hash, File ID and the Recovery Set ID are valid — the engine accepts them as
/// it would a set from the wild. Without the app's guard (`SetMemberPaths`), the symlink cases
/// here make a repair create files outside the root (measured with the vendored CLI).
struct HostileMemberPathTests {
    private struct Tree {
        let base: URL
        var root: URL { base.appendingPathComponent("root") }
        var outside: URL { base.appendingPathComponent("outside") }
        var anchor: URL { root.appendingPathComponent("set.par2") }
    }

    private func pattern(_ size: Int, seed: UInt32) -> Data {
        var state = seed
        return Data(
            (0..<size).map { _ in
                state = state &* 1_664_525 &+ 1_013_904_223
                return UInt8(truncatingIfNeeded: state >> 24)
            })
    }

    /// root/m1, root/m2 protected by root/set.par2 (+ volumes), and an empty outside/ folder.
    private func makeSet(recoveryBlocks: UInt32 = 6) async throws -> Tree {
        let tree = Tree(
            base: FileManager.default.temporaryDirectory
                .appendingPathComponent("hostile-\(UUID().uuidString)"))
        for dir in [tree.root, tree.outside] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let files = [
            tree.root.appendingPathComponent("m1"), tree.root.appendingPathComponent("m2"),
        ]
        try pattern(20_000, seed: 1).write(to: files[0])
        try pattern(20_000, seed: 2).write(to: files[1])
        let anchor = tree.anchor
        let created: Bool = await withCheckedContinuation { continuation in
            EngineRunSupport.serialQueue.async {
                let ok =
                    (try? Par2Create.createSet(
                        parFile: anchor, files: files, blockSize: 4096,
                        recoveryBlockCount: recoveryBlocks))
                    != nil
                continuation.resume(returning: ok)
            }
        }
        try #require(created)
        return tree
    }

    private func repair(_ tree: Tree) async throws -> [EngineEvent] {
        try await run(tree, repairs: true)
    }

    private func run(_ tree: Tree, repairs: Bool) async throws -> [EngineEvent] {
        let route = SessionRoute(
            mode: .verifyRepair, folderBookmark: try? ScopedAccess.bookmark(for: tree.root),
            anchorBookmark: try ScopedAccess.bookmark(for: tree.anchor))
        var events: [EngineEvent] = []
        for await event in EmbeddedEngine(repairsAutomatically: repairs).run(route) {
            events.append(event)
        }
        return events
    }

    private func statuses(_ events: [EngineEvent]) -> [DocStatus] {
        events.compactMap {
            if case .docStatusChanged(let status) = $0 { return status }
            return nil
        }
    }

    private func refusal(_ events: [EngineEvent]) -> String? {
        guard case .finished(.failure(.launchFailed(let reason)))? = events.last else { return nil }
        return reason
    }

    private func outsideIsEmpty(_ tree: Tree) throws -> Bool {
        try FileManager.default.contentsOfDirectory(atPath: tree.outside.path).isEmpty
    }

    @Test func aMemberThroughAFolderLinkOutOfTheRootIsRefused() async throws {
        let tree = try await makeSet()
        defer { try? FileManager.default.removeItem(at: tree.base) }
        try Par2SetRenamer.rename(in: tree.root, ["m1": "link/x.bin"])
        try FileManager.default.removeItem(at: tree.root.appendingPathComponent("m1"))
        try FileManager.default.createSymbolicLink(
            at: tree.root.appendingPathComponent("link"), withDestinationURL: tree.outside)

        let events = try await repair(tree)
        #expect(refusal(events)?.contains("symbolic link") == true)
        #expect(try outsideIsEmpty(tree))
    }

    @Test func aDanglingLinkAtAMemberIsRefused() async throws {
        let tree = try await makeSet()
        defer { try? FileManager.default.removeItem(at: tree.base) }
        try Par2SetRenamer.rename(in: tree.root, ["m1": "dl"])
        try FileManager.default.removeItem(at: tree.root.appendingPathComponent("m1"))
        try FileManager.default.createSymbolicLink(
            at: tree.root.appendingPathComponent("dl"),
            withDestinationURL: tree.outside.appendingPathComponent("new.bin"))

        let events = try await repair(tree)
        #expect(refusal(events) != nil)
        #expect(try outsideIsEmpty(tree))
    }

    @Test(arguments: ["..", "sub/..", "."])
    func aDotComponentIsRefused(name: String) async throws {
        let tree = try await makeSet()
        defer { try? FileManager.default.removeItem(at: tree.base) }
        try FileManager.default.createDirectory(
            at: tree.root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Par2SetRenamer.rename(in: tree.root, ["m1": name])
        try FileManager.default.removeItem(at: tree.root.appendingPathComponent("m1"))

        let events = try await repair(tree)
        #expect(refusal(events)?.contains("not a plain path") == true)
        #expect(FileManager.default.fileExists(atPath: tree.root.path))
        #expect(try outsideIsEmpty(tree))
    }

    @Test func twoNamesForOneFileAreRefusedBeforeAnythingMoves() async throws {
        let tree = try await makeSet()
        defer { try? FileManager.default.removeItem(at: tree.base) }
        try Par2SetRenamer.rename(in: tree.root, ["m1": "A.bin", "m2": "a.bin"])
        let kept = tree.root.appendingPathComponent("A.bin")
        try FileManager.default.moveItem(at: tree.root.appendingPathComponent("m1"), to: kept)
        try FileManager.default.removeItem(at: tree.root.appendingPathComponent("m2"))
        let before = try Data(contentsOf: kept)

        let events = try await repair(tree)
        #expect(refusal(events)?.contains("same file") == true)
        // Before the guard the repair moved A.bin aside as a.bin.1 and then failed.
        #expect(try Data(contentsOf: kept) == before)
    }

    /// Two hard links to one file (a folder deduplicated with `jdupes -L` or `rdfind`) are two
    /// honest members: the set verifies, and when the shared content is damaged a repair
    /// restores each name as a file of its own, keeping the damaged original beside each.
    @Test func hardLinkedIdenticalMembersVerifyAndRepair() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("hardlink-\(UUID().uuidString)")
        let root = base.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let a = root.appendingPathComponent("a.bin")
        let b = root.appendingPathComponent("b.bin")
        let c = root.appendingPathComponent("c.bin")
        let shared = pattern(20_000, seed: 7)
        try shared.write(to: a)
        try FileManager.default.linkItem(at: a, to: b)
        try pattern(20_000, seed: 8).write(to: c)
        let anchor = root.appendingPathComponent("set.par2")
        let created: Bool = await withCheckedContinuation { continuation in
            EngineRunSupport.serialQueue.async {
                let ok =
                    (try? Par2Create.createSet(
                        parFile: anchor, files: [a, b, c], blockSize: 4096,
                        recoveryBlockCount: 12)) != nil
                continuation.resume(returning: ok)
            }
        }
        try #require(created)
        let tree = Tree(base: base)

        let verify = try await run(tree, repairs: false)
        #expect(refusal(verify) == nil)
        #expect(statuses(verify).last == .allFilesOK)

        // Damage the shared content in place: both names see it.
        var bytes = try Data(contentsOf: a)
        for index in 5_000..<9_000 { bytes[index] ^= 0x5A }
        let handle = try FileHandle(forWritingTo: a)
        try handle.write(contentsOf: bytes)
        try handle.close()
        #expect(try Data(contentsOf: b) == bytes)

        let repair = try await run(tree, repairs: true)
        #expect(statuses(repair).last == .restoredSuccessfully)
        #expect(try Data(contentsOf: a) == shared)
        #expect(try Data(contentsOf: b) == shared)
        #expect(try Data(contentsOf: a.appendingPathExtension("1")) == bytes)
        #expect(try Data(contentsOf: b.appendingPathExtension("1")) == bytes)
    }

    /// The engine's own guards: a leading `/` and every `../` are rewritten, so the repair
    /// lands inside the root under the escaped name, never at the path the set names.
    @Test func parentAndAbsoluteNamesAreRepairedInsideTheRoot() async throws {
        let tree = try await makeSet(recoveryBlocks: 12)
        defer { try? FileManager.default.removeItem(at: tree.base) }
        let absolute = tree.outside.appendingPathComponent("abs.bin").path
        try Par2SetRenamer.rename(in: tree.root, ["m1": "../outside/escape.bin", "m2": absolute])
        try FileManager.default.removeItem(at: tree.root.appendingPathComponent("m1"))
        try FileManager.default.removeItem(at: tree.root.appendingPathComponent("m2"))

        _ = try await repair(tree)
        #expect(try outsideIsEmpty(tree))
        #expect(
            FileManager.default.fileExists(
                atPath: tree.root.appendingPathComponent("%2E%2E/outside/escape.bin").path))
        #expect(
            FileManager.default.fileExists(
                atPath: tree.root.appendingPathComponent("%2F" + absolute.dropFirst()).path))
    }
}

/// Rewrites member names inside a PAR2 set made by the engine, rehashing every packet: new
/// File IDs (MD5 of the 16 KiB hash ‖ length ‖ name), a re-sorted Main packet, a new Recovery
/// Set ID, and fresh packet MD5s throughout. Test-only.
enum Par2SetRenamer {
    private static let magic = Data("PAR2\0PKT".utf8)
    private static let mainType = Data("PAR 2.0\0Main\0\0\0\0".utf8)
    private static let descType = Data("PAR 2.0\0FileDesc".utf8)
    private static let ifscType = Data("PAR 2.0\0IFSC\0\0\0\0".utf8)
    private static let unicodeType = Data("PAR 2.0\0UniFileN".utf8)

    private static func le64(_ data: Data, _ offset: Int) -> UInt64 {
        (0..<8).reduce(UInt64(0)) { $0 | UInt64(data[data.startIndex + offset + $1]) << (8 * $1) }
    }

    private static func packets(_ data: Data) -> [(type: Data, body: Data)] {
        var result: [(Data, Data)] = []
        var index = data.startIndex
        while index + 64 <= data.endIndex {
            guard data[index..<(index + 8)] == magic else {
                index += 4
                continue
            }
            let length = Int(le64(data, index - data.startIndex + 8))
            result.append(
                (
                    Data(data[(index + 48)..<(index + 64)]),
                    Data(data[(index + 64)..<(index + length)])
                ))
            index += length
        }
        return result
    }

    private static func packet(setID: Data, type: Data, body: Data) -> Data {
        var body = body
        while body.count % 4 != 0 { body.append(0) }
        var after = setID
        after.append(type)
        after.append(body)
        var out = magic
        let length = UInt64(64 + body.count)
        out.append(Data((0..<8).map { UInt8(truncatingIfNeeded: length >> (8 * UInt64($0))) }))
        out.append(MD5Digest.hash(after).bytes)
        out.append(after)
        return out
    }

    static func rename(in folder: URL, _ renames: [String: String]) throws {
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasSuffix(".par2") }.sorted()
        var parsed: [String: [(type: Data, body: Data)]] = [:]
        for file in files {
            parsed[file] = packets(try Data(contentsOf: folder.appendingPathComponent(file)))
        }
        var idMap: [Data: (id: Data, name: Data)] = [:]
        var mainBody: Data?
        for packets in parsed.values {
            for (type, body) in packets {
                if type == descType {
                    let oldID = body.subdata(in: 0..<16)
                    let hash16k = body.subdata(in: 32..<48)
                    let length = body.subdata(in: 48..<56)
                    var nameBytes = body.subdata(in: 56..<body.count)
                    while nameBytes.last == 0 { nameBytes.removeLast() }
                    let name = String(decoding: nameBytes, as: UTF8.self)
                    let newName = Data((renames[name] ?? name).utf8)
                    idMap[oldID] = (
                        MD5Digest.hash(parts: [hash16k, length, newName]).bytes, newName
                    )
                } else if type == mainType, mainBody == nil {
                    mainBody = body
                }
            }
        }
        let main = try #require(mainBody)
        let count = Int(main[main.startIndex + 8]) | Int(main[main.startIndex + 9]) << 8
        let ids = stride(from: 12, to: main.count, by: 16).map { main.subdata(in: $0..<($0 + 16)) }
        let sortLE = { (a: Data, b: Data) in
            [UInt8](a.reversed()).lexicographicallyPrecedes([UInt8](b.reversed()))
        }
        let recovery = ids.prefix(count).compactMap { idMap[$0]?.id }.sorted(by: sortLE)
        let others = ids.dropFirst(count).compactMap { idMap[$0]?.id }.sorted(by: sortLE)
        var newMain = main.subdata(in: 0..<12)
        for id in recovery + others { newMain.append(id) }
        let setID = MD5Digest.hash(newMain).bytes
        for (file, packets) in parsed {
            var out = Data()
            for (type, body) in packets {
                var body = body
                if type == mainType {
                    body = newMain
                } else if type == descType, let entry = idMap[body.subdata(in: 0..<16)] {
                    body = entry.id + body.subdata(in: 16..<56) + entry.name
                } else if type == ifscType || type == unicodeType,
                    let entry = idMap[body.subdata(in: 0..<16)]
                {
                    body = entry.id + body.subdata(in: 16..<body.count)
                }
                out.append(packet(setID: setID, type: type, body: body))
            }
            try out.write(to: folder.appendingPathComponent(file))
        }
    }
}
