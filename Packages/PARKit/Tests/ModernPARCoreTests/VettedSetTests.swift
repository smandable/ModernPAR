import Foundation
import Par2Kit
import Testing

@testable import ModernPARCore

/// The set the app reads, lists and vets is the set the engine is given: it takes the set ID
/// of the first valid packet it reads, and the first Main of that set it can load.
struct VettedSetTests {

    private func run(_ anchor: URL, in dir: URL) async throws -> [EngineEvent] {
        let route = SessionRoute(
            mode: .verifyRepair, folderBookmark: try? ScopedAccess.bookmark(for: dir),
            anchorBookmark: try ScopedAccess.bookmark(for: anchor), autoRepair: false)
        var events: [EngineEvent] = []
        for await event in EmbeddedEngine(repairsAutomatically: false).run(route) {
            events.append(event)
        }
        return events
    }

    private func refusal(_ events: [EngineEvent]) -> String? {
        guard case .finished(.failure(.launchFailed(let reason)))? = events.last else { return nil }
        return reason
    }

    private func garbage() -> Data { Data(repeating: 7, count: 4000) }

    @Test func theAnchorsFirstPacketNamesTheSet() async throws {
        // [a packet of set A][a clean Main of set B][a Main of set A repeating a File ID]
        let dir = try Par2Builder.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let repeated = Par2Builder.fileDesc(name: "a.bin", length: 1000, contentSeed: 1)
        let mainA = Par2Builder.mainBody(
            sliceSize: 1000, recoveryIDs: [repeated.fileID, repeated.fileID])
        let setA = MD5Digest.hash(mainA).bytes
        let other = Par2Builder.indexFile(sliceSize: 1000, recoveryFiles: [("b.bin", 1000)])
        var data = Par2Builder.packet(
            type: Par2Parser.PacketType.creator, setID: setA, body: Data("test".utf8))
        data.append(other.data)
        data.append(Par2Builder.packet(type: Par2Parser.PacketType.main, setID: setA, body: mainA))
        data.append(
            Par2Builder.packet(
                type: Par2Parser.PacketType.fileDescription, setID: setA, body: repeated.body))
        let anchor = try Par2Builder.write(data, name: "set.par2", in: dir)

        #expect(try Par2Parser.loadSet(anchor: anchor).setID.bytes == setA)
        #expect(refusal(try await run(anchor, in: dir))?.contains("same file ID") == true)
    }

    @Test func aMainTooLargeForTheEngineIsPassedOverAsItDoes() async throws {
        // One set ID, two Mains: the first lists 32769 File IDs, which the engine will not
        // load, so it takes the second, which repeats one.
        let dir = try Par2Builder.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = Par2Builder.fileDesc(name: "a.bin", length: 1000, contentSeed: 1)
        let b = Par2Builder.fileDesc(name: "b.bin", length: 1000, contentSeed: 2)
        let fillers = (0..<32768).map { MD5Digest.hash(Data("filler\($0)".utf8)).bytes }
        let big = Par2Builder.mainBody(sliceSize: 1000, recoveryIDs: [b.fileID] + fillers)
        let setID = MD5Digest.hash(big).bytes
        let small = Par2Builder.mainBody(sliceSize: 1000, recoveryIDs: [a.fileID, a.fileID])
        var data = Par2Builder.packet(type: Par2Parser.PacketType.main, setID: setID, body: big)
        data.append(Par2Builder.packet(type: Par2Parser.PacketType.main, setID: setID, body: small))
        for desc in [a, b] {
            data.append(
                Par2Builder.packet(
                    type: Par2Parser.PacketType.fileDescription, setID: setID, body: desc.body))
        }
        let anchor = try Par2Builder.write(data, name: "set.par2", in: dir)

        #expect(try Par2Parser.loadSet(anchor: anchor).recoveryFileIDs.count == 2)
        #expect(refusal(try await run(anchor, in: dir))?.contains("same file ID") == true)
    }

    @Test func anAnchorWithNoPacketsTakesTheSetFromItsOwnVolumes() throws {
        // A foreign set sorting first in the folder must not stand in for the set the engine
        // reads next: the anchor's own volumes.
        let dir = try Par2Builder.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let anchor = try Par2Builder.write(garbage(), name: "set.par2", in: dir)
        let foreign = Par2Builder.indexFile(sliceSize: 1000, recoveryFiles: [("b.bin", 1000)])
        _ = try Par2Builder.write(foreign.data, name: "aaa.par2", in: dir)
        let own = Par2Builder.indexFile(sliceSize: 1000, recoveryFiles: [("a.bin", 1000)])
        _ = try Par2Builder.write(own.data, name: "set.vol00+01.par2", in: dir)

        let set = try Par2Parser.loadSet(anchor: anchor)
        #expect(set.setID.bytes == own.setID)
        #expect(set.descriptions.values.map(\.preferredName) == ["a.bin"])
    }

    @Test func anAnchorWithNoPacketsAndTwoSetsInItsVolumesIsRefused() async throws {
        // The engine reads the volumes in directory order, so either set could be the one it
        // uses: no set is assembled and nothing runs.
        let dir = try Par2Builder.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let anchor = try Par2Builder.write(garbage(), name: "set.par2", in: dir)
        let first = Par2Builder.indexFile(sliceSize: 1000, recoveryFiles: [("a.bin", 1000)])
        _ = try Par2Builder.write(first.data, name: "set.vol00+01.par2", in: dir)
        let second = Par2Builder.indexFile(sliceSize: 1000, recoveryFiles: [("b.bin", 1000)])
        _ = try Par2Builder.write(second.data, name: "set.vol01+02.par2", in: dir)

        #expect(throws: Par2Parser.ParseError.moreThanOneSet) {
            _ = try Par2Parser.loadSet(anchor: anchor)
        }
        #expect(refusal(try await run(anchor, in: dir)) != nil)
    }

    @Test func aSetTheAppCannotReadIsNeverRun() async throws {
        // Guard: with no readable set the engine is not started, so a folder file the engine
        // would also read (here `set.par2.bak`) cannot bring in a set nobody vetted.
        let dir = try Par2Builder.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let anchor = try Par2Builder.write(garbage(), name: "set.par2", in: dir)
        let hidden = Par2Builder.indexFile(sliceSize: 1000, recoveryFiles: [("c.bin", 1000)])
        _ = try Par2Builder.write(hidden.data, name: "set.par2.bak", in: dir)

        let events = try await run(anchor, in: dir)
        #expect(refusal(events)?.contains("could not be read") == true)
        #expect(
            !events.contains {
                if case .logLine(let line) = $0 { line.hasPrefix("Loading") } else { false }
            })
    }

    @Test(arguments: [
        ("set.par2", "set.vol00+01.par2", true),
        ("set.vol03+04.par2", "set.vol00+01.par2", true),
        ("set.vol03+04.PAR2", "set.x.PAR2", true),
        ("set.par2", "set.par2.bak", false),
        ("set.par2", "set..par2", false),
        ("set.par2", "Set.vol00+01.par2", false),
        ("set.par2", "aaa.par2", false),
        ("set.par2", "set.vol00+01.Par2", false),
        (".par2", "aaa.par2", true),
    ])
    func theEngineReadsTheSameVolumesByName(anchor: String, other: String, reads: Bool) throws {
        let dir = try Par2Builder.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let anchorURL = try Par2Builder.write(Data(), name: anchor, in: dir)
        let otherURL = try Par2Builder.write(Data(), name: other, in: dir)
        #expect(Par2Parser.engineReadsNext(otherURL, anchor: anchorURL) == reads)
    }
}
