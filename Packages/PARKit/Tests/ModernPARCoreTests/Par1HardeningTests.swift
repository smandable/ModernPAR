import Foundation
import Testing

@testable import ModernPARCore

/// PAR1 sets that are damaged, crafted or simply large: the engine refuses what it cannot
/// handle with a plain reason, never stops the app, and never moves a user's intact file.
@MainActor
struct Par1HardeningTests {

    static let fixtures = Bundle.module.url(forResource: "Fixtures", withExtension: nil)!
        .appendingPathComponent("par1")

    func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("par1-hardening-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func stage(_ subdir: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("par1-hardening-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.copyItem(
            at: Self.fixtures.appendingPathComponent(subdir), to: url)
        return url
    }

    func run(
        anchor: String, in folder: URL, autoRepair: Bool, engine: Par1Engine = Par1Engine()
    ) async throws -> [EngineEvent] {
        var route = SessionRoute(mode: .verifyRepair, autoRepair: autoRepair)
        route.folderBookmark = try? ScopedAccess.bookmark(for: folder)
        route.anchorBookmark = try ScopedAccess.bookmark(
            for: folder.appendingPathComponent(anchor))
        var events: [EngineEvent] = []
        for await event in engine.run(route) { events.append(event) }
        return events
    }

    func finalStatus(_ events: [EngineEvent]) -> DocStatus? {
        var status: DocStatus?
        for event in events {
            if case .docStatusChanged(let s) = event { status = s }
        }
        return status
    }

    func logs(_ events: [EngineEvent]) -> [String] {
        events.compactMap {
            if case .logLine(let line) = $0 { return line } else { return nil }
        }
    }

    func entry(_ name: String, _ payload: Data, status: UInt64 = 1) -> Par1Builder.File {
        Par1Builder.File(
            name: name, size: UInt64(payload.count), md5: MD5Digest.hash(payload).bytes,
            status: status)
    }

    /// Writes an index and one parity volume for `files`. The volume's data area is two
    /// bytes, so two-byte members keep every size consistent.
    func writeSet(_ files: [Par1Builder.File], in folder: URL) throws {
        try Par1Builder.archive(files: files)
            .write(to: folder.appendingPathComponent("set.par"))
        try Par1Builder.archive(files: files, volumeNumber: 1, comment: "x")
            .write(to: folder.appendingPathComponent("set.p01"))
    }

    func contents(of folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    // MARK: - Roster size

    /// A roster with more in-set entries than the format has indices for is refused like
    /// any other malformed index, with a reason the window can show.
    @Test func rosterLargerThanTheFormatAllowsIsRefused() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let present = Data([0x41, 0x42])
        try present.write(to: folder.appendingPathComponent("a.bin"))
        var files = (0..<255).map { _ in entry("a.bin", present) }
        files.append(entry("b.bin", Data([0x43, 0x44])))
        try writeSet(files, in: folder)

        let events = try await run(anchor: "set.par", in: folder, autoRepair: false)
        #expect(finalStatus(events) == .notValid)
        #expect(logs(events).contains { $0.contains("256 protected files") })

        // Opening the set shows the same reason in the window.
        let session = OperationSession()
        session.open(folder.appendingPathComponent("set.par"))
        for _ in 0..<400 where session.docStatus != .notValid {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(session.docStatus == .notValid)
        #expect(session.log.contains { $0.contains("more than the 255 the format allows") })
    }

    /// The parser counts only protected entries against the limit: files listed for
    /// reference (not in the parity set) take no recovery index.
    @Test func referenceEntriesDoNotCountAgainstTheLimit() throws {
        let payload = Data([0x41, 0x42])
        var files = (0..<255).map { entry(String(format: "in%03d", $0), payload) }
        files += (0..<10).map { entry(String(format: "ref%02d", $0), payload, status: 0) }
        #expect(try Par1Parser.parse(Par1Builder.archive(files: files)).files.count == 265)

        files.append(entry("one-too-many", payload))
        #expect(throws: Par1Parser.ParseError.tooManyFiles(256)) {
            _ = try Par1Parser.parse(Par1Builder.archive(files: files))
        }
    }

    /// The decoder refuses positions and volume numbers no real set can produce, instead of
    /// reaching the coefficient table's preconditions.
    @Test func decoderRefusesAnImpossibleSystem() {
        let all = Array(1...256)
        #expect(
            Par1RS.Decoder(
                missing: [256], intact: Array(all.dropLast()), availableVolumes: [1],
                fileCount: 256) == nil)
        #expect(
            Par1RS.Decoder(missing: [4], intact: [1, 2], availableVolumes: [1], fileCount: 3)
                == nil)
        #expect(
            Par1RS.Decoder(missing: [1], intact: [1, 2], availableVolumes: [1], fileCount: 3)
                == nil)
        #expect(
            Par1RS.Decoder(missing: [3], intact: [1, 2], availableVolumes: [0], fileCount: 3)
                == nil)
        #expect(
            Par1RS.Decoder(missing: [3], intact: [1, 2], availableVolumes: [256], fileCount: 3)
                == nil)
        #expect(
            Par1RS.Decoder(missing: [3], intact: [1, 2], availableVolumes: [1], fileCount: 3)
                != nil)
    }

    /// A name that cannot be a file in the set's folder refuses the whole index.
    @Test func unusableRosterNamesAreRefused() {
        for name in ["", "/", ".", "..", "a\u{0}b"] {
            #expect(throws: Par1Parser.ParseError.malformedFileList) {
                _ = try Par1Parser.parse(
                    Par1Builder.archive(files: [entry(name, Data([1, 2]))]))
            }
        }
    }

    // MARK: - Roster names

    /// Two roster entries with one name: the intact file on disk stays where it is.
    @Test func duplicateRosterNamesNeverMoveAnIntactFileAside() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let present = Data([0x41, 0x42])
        let file = folder.appendingPathComponent("x.bin")
        try present.write(to: file)
        try writeSet([entry("x.bin", present), entry("x.bin", Data([0x43, 0x44]))], in: folder)

        let events = try await run(anchor: "set.par", in: folder, autoRepair: true)
        #expect((try? Data(contentsOf: file)) == present)
        #expect(
            !FileManager.default.fileExists(atPath: folder.appendingPathComponent("x.bin.1").path))
        #expect(finalStatus(events) == .notValid)
        #expect(logs(events).contains { $0.contains("lists “x.bin” more than once") })
        #expect(try contents(of: folder) == ["set.p01", "set.par", "x.bin"])
    }

    /// Names that differ only in case or in Unicode normalization are one file on a Mac
    /// disk, so they collide too.
    @Test func rosterNamesCollidingByCaseOrNormalizationAreRefused() {
        let payload = Data([1, 2])
        let pairs = [("Movie.AVI", "movie.avi"), ("caf\u{E9}.txt", "cafe\u{301}.txt")]
        for (first, second) in pairs {
            let archive = Par1Builder.archive(files: [
                entry(first, payload), entry(second, Data([3, 4])),
            ])
            #expect(throws: Par1Parser.ParseError.duplicateName(second)) {
                _ = try Par1Parser.parse(archive)
            }
        }
    }

    /// A roster entry named like one of the set's own volumes never moves that volume aside.
    @Test func aRosterNameEqualToAVolumeIsRefused() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let present = Data([0x41, 0x42])
        try present.write(to: folder.appendingPathComponent("a.bin"))
        try writeSet([entry("a.bin", present), entry("SET.P01", Data([0x43, 0x44]))], in: folder)
        let volume = try Data(contentsOf: folder.appendingPathComponent("set.p01"))

        let events = try await run(anchor: "set.par", in: folder, autoRepair: true)
        #expect(finalStatus(events) == .notValid)
        #expect(logs(events).contains { $0.contains("one of the set's own PAR files") })
        #expect(try contents(of: folder) == ["a.bin", "set.p01", "set.par"])
        #expect(try Data(contentsOf: folder.appendingPathComponent("set.p01")) == volume)
    }
}
