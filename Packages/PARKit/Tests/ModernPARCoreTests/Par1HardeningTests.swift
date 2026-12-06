import Foundation
import Testing
import os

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

    func failure(_ events: [EngineEvent]) -> EngineError? {
        for event in events.reversed() {
            if case .finished(.failure(let error)) = event { return error }
        }
        return nil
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

    final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }
        func resume() {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume()
        }
    }

    /// Waits until `condition` holds for the session, woken by observation (no polling, no
    /// clock).
    func waitUntil(
        _ session: OperationSession, _ condition: @escaping (OperationSession) -> Bool
    ) async {
        while !condition(session) {
            await withCheckedContinuation { continuation in
                let once = Once(continuation)
                let holds = withObservationTracking {
                    condition(session)
                } onChange: {
                    once.resume()
                }
                if holds { once.resume() }
            }
        }
    }

    /// Permission tests mean nothing to root, who reads and writes regardless.
    nonisolated static let notRoot = getuid() != 0

    func contents(of folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    // MARK: - Roster size

    /// A roster with more in-set entries than the format has indices for is refused like
    /// any other malformed index, with a reason the window can show.
    // Five minutes, not one: CI runs every test target in one process on a three-core
    // runner, so a test can wait well over a minute for its turn. The limit is there to
    // stop a wedged test, not to measure speed.
    @Test(.timeLimit(.minutes(5)))
    func rosterLargerThanTheFormatAllowsIsRefused() async throws {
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
        await waitUntil(session) { $0.docStatus == .notValid }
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

    /// A `/` followed by a combining mark is still a separator: only the last part is the
    /// name, so the member stays in the set's folder.
    @Test func aRosterNameIsCutAtEverySlash() throws {
        let parsed = try Par1Parser.parse(
            Par1Builder.archive(files: [entry("../\u{301}b", Data([1, 2]))]))
        #expect(parsed.files.map(\.name) == ["\u{301}b"])
        #expect(throws: Par1Parser.ParseError.malformedFileList) {
            _ = try Par1Parser.parse(
                Par1Builder.archive(files: [entry("a/\u{301}/", Data([1, 2]))]))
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

    /// Pairs of names that are one file on a disk that ignores case (APFS's folding: also
    /// ß/ss, the ﬁ ligature, and the old Cyrillic letter forms Foundation does not fold).
    static let oneFileIgnoringCase = [
        ("Movie.AVI", "movie.avi"), ("caf\u{E9}.txt", "cafe\u{301}.txt"),
        ("Stra\u{DF}e.txt", "Strasse.txt"), ("\u{FB01}le.txt", "file.txt"),
        ("\u{1C80}.txt", "\u{0412}.txt"),
    ]
    /// Pairs that are two files even there.
    static let twoFilesIgnoringCase = [("\u{131}.txt", "I.txt"), ("\u{130}.txt", "i.txt")]

    /// Names that differ only in case or normalization are not refused when the set is
    /// read — a case-sensitive disk holds both — but on a disk where they are one file the
    /// run refuses the set before it touches anything.
    @Test func rosterNamesThatAreOneFileOnThisDiskAreRefused() async throws {
        for (first, second) in Self.oneFileIgnoringCase {
            let archive = Par1Builder.archive(files: [
                entry(first, Data([1, 2])), entry(second, Data([3, 4])),
            ])
            #expect(throws: Never.self) { _ = try Par1Parser.parse(archive) }

            let folder = try scratch()
            defer { try? FileManager.default.removeItem(at: folder) }
            guard !Par1FolderNames(folder: folder).caseSensitive else { continue }
            let present = Data([0x41, 0x42])
            try present.write(to: folder.appendingPathComponent(first))
            try writeSet([entry(first, present), entry(second, Data([0x39, 0x42]))], in: folder)
            let before = try contents(of: folder)

            let events = try await run(anchor: "set.par", in: folder, autoRepair: true)
            #expect(finalStatus(events) == .notValid, "\(first)")
            #expect(logs(events).contains { $0.contains("which are one file on this disk") })
            #expect(try contents(of: folder) == before)
            #expect(try Data(contentsOf: folder.appendingPathComponent(first)) == present)
        }
    }

    /// The rule the engine uses when neither name is on disk agrees with the disk itself.
    @Test func theCaseRuleMatchesTheDisk() throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let names = Par1FolderNames(folder: folder)
        let pairs =
            Self.oneFileIgnoringCase.map { ($0, true) }
            + Self.twoFilesIgnoringCase.map { ($0, false) }
        for ((first, second), oneFileWhenIgnoringCase) in pairs {
            // By the rule (neither name exists yet).
            #expect(
                names.sameFile(first, second) == (oneFileWhenIgnoringCase && !names.caseSensitive))
            // By the disk.
            let url = folder.appendingPathComponent(first)
            try Data([1]).write(to: url)
            let diskSaysOne = FileManager.default.fileExists(
                atPath: folder.appendingPathComponent(second).path)
            #expect(names.sameFile(first, second) == diskSaysOne, "\(first) / \(second)")
            if !names.caseSensitive && !first.utf8.elementsEqual(second.utf8) {
                #expect(diskSaysOne == oneFileWhenIgnoringCase, "\(first) / \(second)")
            }
            try FileManager.default.removeItem(at: url)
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

    // MARK: - Damaged index

    /// Flips one bit of "one.dat" in the five-file index, leaving the set hash intact.
    func garbleOneName(in folder: URL) throws {
        let index = folder.appendingPathComponent("fivefiles.par")
        var data = try Data(contentsOf: index)
        let name = "one.dat".data(using: .utf16LittleEndian)!
        let range = try #require(data.range(of: name))
        data[range.lowerBound] ^= 0x01  // "one.dat" → "nne.dat"
        try data.write(to: index)
    }

    /// An index whose control hash fails has names that cannot be trusted: with no intact
    /// copy of the roster, a file that is intact under its real name is not renamed to match
    /// one of them, and the run says why nothing was repaired.
    @Test func anIndexFailingItsControlHashDoesNotRenameIntactFiles() async throws {
        let folder = try stage("five-files")
        defer { try? FileManager.default.removeItem(at: folder) }
        try garbleOneName(in: folder)
        for volume in ["fivefiles.p01", "fivefiles.p02", "fivefiles.p03"] {
            try FileManager.default.removeItem(at: folder.appendingPathComponent(volume))
        }
        let before = try contents(of: folder)

        let events = try await run(anchor: "fivefiles.par", in: folder, autoRepair: true)
        #expect(
            FileManager.default.fileExists(atPath: folder.appendingPathComponent("one.dat").path))
        #expect(
            !FileManager.default.fileExists(atPath: folder.appendingPathComponent("nne.dat").path))
        #expect(finalStatus(events) == .cannotRestore)
        #expect(logs(events).contains { $0.contains("cannot be trusted") })
        #expect(try contents(of: folder) == before)
    }

    /// With an intact parity volume beside the damaged index, the volume's roster is used:
    /// every file checks out under its real name and nothing is renamed.
    @Test func aDamagedIndexTakesItsNamesFromAnIntactVolume() async throws {
        let folder = try stage("five-files")
        defer { try? FileManager.default.removeItem(at: folder) }
        try garbleOneName(in: folder)
        let before = try contents(of: folder)

        let events = try await run(anchor: "fivefiles.par", in: folder, autoRepair: true)
        #expect(finalStatus(events) == .allFilesOK)
        #expect(logs(events).contains { $0.contains("read from fivefiles.p01 instead") })
        // The log says which names the damaged index gave differently.
        #expect(
            logs(events).contains {
                $0.contains("fivefiles.p01 names “one.dat”, which fivefiles.par lists differently")
            })
        #expect(try contents(of: folder) == before)
    }

    /// Makes the five-file index's list unreadable: its first entry's size field claims more
    /// bytes than the list holds.
    func breakTheFileList(in folder: URL) throws {
        let index = folder.appendingPathComponent("fivefiles.par")
        var data = try Data(contentsOf: index)
        data[0x60 + 7] = 0x7F
        try data.write(to: index)
        #expect(throws: Par1Parser.ParseError.malformedFileList) {
            _ = try Par1Parser.parse(fileURL: index)
        }
    }

    /// An index whose file list cannot be read at all still opens and repairs from an intact
    /// volume's list, and says so.
    @Test func anUnreadableIndexListFallsBackToAnIntactVolume() async throws {
        let folder = try stage("five-files")
        defer { try? FileManager.default.removeItem(at: folder) }
        try breakTheFileList(in: folder)
        let target = folder.appendingPathComponent("three.dat")
        let original = try Data(contentsOf: target)
        var damaged = original
        damaged[5] ^= 0xFF
        try damaged.write(to: target)

        let events = try await run(anchor: "fivefiles.par", in: folder, autoRepair: true)
        #expect(finalStatus(events) == .restoredSuccessfully)
        #expect(
            logs(events).contains {
                $0.contains("fivefiles.par is damaged (The PAR1 file's list of files is damaged.)")
                    && $0.contains("read from fivefiles.p01 instead")
            })
        #expect(try Data(contentsOf: target) == original)
    }

    /// What the window opens with: the same fallback, through one call.
    @Test func resolvingAnUnreadableIndexGivesTheVolumeList() throws {
        let folder = try stage("five-files")
        defer { try? FileManager.default.removeItem(at: folder) }
        try breakTheFileList(in: folder)

        let resolved = try Par1Roster.resolve(
            anchor: folder.appendingPathComponent("fivefiles.par"))
        #expect(resolved.rosterSource.lastPathComponent == "fivefiles.p01")
        #expect(resolved.namesTrusted)
        #expect(resolved.archive.files.map(\.name).contains("one.dat"))
        #expect(resolved.notes.contains { $0.contains("read from fivefiles.p01 instead") })

        // Intact: the anchor's own list, no notes.
        let intact = try stage("five-files")
        defer { try? FileManager.default.removeItem(at: intact) }
        let plain = try Par1Roster.resolve(anchor: intact.appendingPathComponent("fivefiles.par"))
        #expect(plain.rosterSource.lastPathComponent == "fivefiles.par")
        #expect(plain.notes.isEmpty)

        // With nothing to fall back on, the anchor's own error.
        for volume in ["fivefiles.p01", "fivefiles.p02", "fivefiles.p03"] {
            try FileManager.default.removeItem(at: folder.appendingPathComponent(volume))
        }
        #expect(throws: Par1Parser.ParseError.malformedFileList) {
            _ = try Par1Roster.resolve(anchor: folder.appendingPathComponent("fivefiles.par"))
        }
    }

    /// When the intact files of the set disagree about the names, none of them is trusted:
    /// a file present under one volume's name is not renamed to the other's.
    @Test func intactVolumesThatDisagreeAreNotTrustedForNames() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let a = Data([0x41, 0x42])
        let b = Data([0x39, 0x42])
        try a.write(to: folder.appendingPathComponent("a.bin"))
        try b.write(to: folder.appendingPathComponent("c.bin"))
        var index = Par1Builder.archive(files: [entry("a.bin", a), entry("b.bin", b)])
        index[0x60 + 0x28] ^= 0xFF  // a 16k hash: the control hash fails, the list still reads
        try index.write(to: folder.appendingPathComponent("set.par"))
        try Par1Builder.archive(
            files: [entry("a.bin", a), entry("b.bin", b)], volumeNumber: 1, comment: "x"
        ).write(to: folder.appendingPathComponent("set.p01"))
        try Par1Builder.archive(
            files: [entry("a.bin", a), entry("c.bin", b)], volumeNumber: 2, comment: "y"
        ).write(to: folder.appendingPathComponent("set.p02"))
        let before = try contents(of: folder)

        let events = try await run(anchor: "set.par", in: folder, autoRepair: true)
        #expect(logs(events).contains { $0.contains("do not list the same files") })
        #expect(!logs(events).contains { $0.contains("Renamed") })
        #expect(try contents(of: folder) == before)
    }

    /// The intact volume's roster also drives a repair: a damaged file is rebuilt under its
    /// real name, never the garbled one.
    @Test func aDamagedIndexStillRepairsByTheIntactRoster() async throws {
        let folder = try stage("five-files")
        defer { try? FileManager.default.removeItem(at: folder) }
        try garbleOneName(in: folder)
        let target = folder.appendingPathComponent("one.dat")
        let original = try Data(contentsOf: target)
        try FileManager.default.removeItem(at: target)

        let events = try await run(anchor: "fivefiles.par", in: folder, autoRepair: true)
        #expect(finalStatus(events) == .restoredSuccessfully)
        #expect(try Data(contentsOf: target) == original)
        #expect(
            !FileManager.default.fileExists(atPath: folder.appendingPathComponent("nne.dat").path))
    }

    // MARK: - Open files

    /// `count` two-byte files named f000.bin, f001.bin, …
    func makeFiles(_ count: Int, in folder: URL) throws -> [URL] {
        try (0..<count).map { i in
            let url = folder.appendingPathComponent(String(format: "f%03d.bin", i))
            try Data([UInt8(i & 0xFF), 0x01]).write(to: url)
            return url
        }
    }

    func create(
        _ name: String, files: [URL], volumes: Int, in folder: URL,
        engine: Par1CreateEngine = Par1CreateEngine()
    ) async -> DocStatus? {
        let request = CreateRequest(
            parFile: folder.appendingPathComponent(name), files: files,
            options: CreateOptions(),
            folderBookmark: try? ScopedAccess.bookmark(for: folder), par1VolumeCount: volumes)
        var events: [EngineEvent] = []
        for await event in engine.create(request) { events.append(event) }
        return finalStatus(events)
    }

    /// A set near the format's file limit creates and repairs while holding only a handful
    /// of files open at once, and the parity it writes is the same as with every file open.
    @Test func aLargeSetWorksWithinASmallOpenFileBudget() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let urls = try makeFiles(250, in: folder)

        let wide = Par1CreateEngine(openFileBudget: 1000)
        #expect(
            await create("wide.par", files: urls, volumes: 5, in: folder, engine: wide)
                == .createdSuccessfully)
        let narrow = Par1CreateEngine(openFileBudget: 8)
        #expect(
            await create("narrow.par", files: urls, volumes: 5, in: folder, engine: narrow)
                == .createdSuccessfully)
        #expect(narrow.openFileStats.peakOpenFiles <= 8)
        #expect(wide.openFileStats.peakOpenFiles > 8)
        for v in 1...5 {
            let ext = String(format: "p%02d", v)
            let a = try Data(contentsOf: folder.appendingPathComponent("wide.\(ext)"))
            let b = try Data(contentsOf: folder.appendingPathComponent("narrow.\(ext)"))
            #expect(a == b)
        }

        try Data([0xEE, 0xEE]).write(to: urls[3])
        try FileManager.default.removeItem(at: urls[200])
        let repairer = Par1Engine(openFileBudget: 8)
        let events = try await run(
            anchor: "narrow.par", in: folder, autoRepair: true, engine: repairer)
        #expect(finalStatus(events) == .restoredSuccessfully)
        #expect(repairer.openFileStats.peakOpenFiles <= 8)
        #expect((try? Data(contentsOf: urls[3])) == Data([3, 0x01]))
        #expect((try? Data(contentsOf: urls[200])) == Data([200, 0x01]))
        #expect(
            (try? Data(contentsOf: folder.appendingPathComponent("f003.bin.1")))
                == Data([0xEE, 0xEE]))
    }

    /// The engines' own budget keeps a 250-file set well inside a Mac app's default limit of
    /// 256 open files.
    @Test func theDefaultBudgetBoundsALargeSet() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let urls = try makeFiles(250, in: folder)
        let creator = Par1CreateEngine()
        #expect(
            await create("set.par", files: urls, volumes: 5, in: folder, engine: creator)
                == .createdSuccessfully)
        #expect((16...128).contains(creator.openFileStats.budget))
        #expect(creator.openFileStats.peakOpenFiles <= creator.openFileStats.budget)

        try Data([0xEE, 0xEE]).write(to: urls[7])
        let repairer = Par1Engine()
        let events = try await run(
            anchor: "set.par", in: folder, autoRepair: true, engine: repairer)
        #expect(finalStatus(events) == .restoredSuccessfully)
        #expect((16...128).contains(repairer.openFileStats.budget))
        #expect(repairer.openFileStats.peakOpenFiles <= repairer.openFileStats.budget)
    }

    /// Within a small budget, the files a pass writes and the parity volumes it reads stay
    /// open for the whole pass; only files beyond the budget are reopened, once per chunk.
    @Test func aPassKeepsItsWritersAndVolumesOpen() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        // Twenty files of three 1 MiB chunks.
        let urls = try (0..<20).map { i -> URL in
            let url = folder.appendingPathComponent(String(format: "f%03d.bin", i))
            try Data(repeating: UInt8(i), count: 2 << 20 + 1).write(to: url)
            return url
        }
        let creator = Par1CreateEngine(openFileBudget: 8)
        #expect(
            await create("set.par", files: urls, volumes: 2, in: folder, engine: creator)
                == .createdSuccessfully)
        // A volume: its header and list written before the pass, then one handle for the
        // whole pass.
        #expect(creator.openFileStats.fileOpens(named: "set.p01") == 3)
        #expect(creator.openFileStats.fileOpens(named: "set.p02") == 3)
        // A source: checked once before the pass; the first stay open for it, the last is
        // reopened for each of its three chunks.
        #expect(creator.openFileStats.fileOpens(named: "f000.bin") == 1)
        #expect(creator.openFileStats.fileOpens(named: "f019.bin") == 1 + 3)
        #expect(creator.openFileStats.peakOpenFiles <= 8)

        try Data(repeating: 0xEE, count: 2 << 20 + 1).write(to: urls[19])
        let repairer = Par1Engine(openFileBudget: 8)
        let events = try await run(
            anchor: "set.par", in: folder, autoRepair: true, engine: repairer)
        #expect(finalStatus(events) == .restoredSuccessfully)
        #expect(repairer.openFileStats.fileOpens(named: "set.p01") <= 2)
        #expect(repairer.openFileStats.fileOpens(named: "f000.bin") <= 2)
        #expect(repairer.openFileStats.fileOpens(named: "f018.bin") == 1 + 3)
        #expect(repairer.openFileStats.peakOpenFiles <= 8)
        #expect(try Data(contentsOf: urls[19]) == Data(repeating: 19, count: 2 << 20 + 1))
    }

    /// A repair whose rebuilt data does not match the roster changes nothing: the damaged
    /// file stays where it was, a pending rename is not made, and no temporary is left.
    @Test func aFailedRepairLeavesTheFolderAsFound() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let urls = try makeFiles(5, in: folder)
        #expect(
            await create("set.par", files: urls, volumes: 1, in: folder) == .createdSuccessfully)
        // Parity that no longer matches the files, under a control hash that still verifies.
        let volume = folder.appendingPathComponent("set.p01")
        var data = try Data(contentsOf: volume)
        data[data.count - 1] ^= 0x5A
        let control = MD5Digest.hash(Data(data[0x20...]))
        for (i, byte) in control.bytes.enumerated() { data[0x10 + i] = byte }
        try data.write(to: volume)
        try Data([0xEE, 0xEE]).write(to: urls[1])
        try FileManager.default.moveItem(
            at: urls[2], to: folder.appendingPathComponent("moved.bin"))
        let before = try contents(of: folder)

        let events = try await run(anchor: "set.par", in: folder, autoRepair: true)
        #expect(finalStatus(events) == .cannotRestore)
        #expect(try contents(of: folder) == before)
        #expect(try Data(contentsOf: urls[1]) == Data([0xEE, 0xEE]))
        #expect(!logs(events).contains { $0.contains("aside") || $0.contains("Renamed") })
    }

    // MARK: - Decoder

    /// With three volumes on hand and two files missing, a volume pair that happens to be
    /// singular is not the end: another pair solves it.
    @Test func decoderFindsASolvableVolumeChoice() throws {
        let missing = [7, 24]
        let intact = (1...24).filter { !missing.contains($0) }
        #expect(
            Par1RS.Decoder(
                missing: missing, intact: intact, availableVolumes: [1, 4], fileCount: 24) == nil)
        #expect(
            Par1RS.Decoder(
                missing: missing, intact: intact, availableVolumes: [1, 5], fileCount: 24) != nil)
        let decoder = try #require(
            Par1RS.Decoder(
                missing: missing, intact: intact, availableVolumes: [1, 4, 5], fileCount: 24))
        #expect(decoder.usedVolumes == [1, 5])
    }

    /// The same damage end to end: files 7 and 24 of a 24-file set gone, only p01, p04 and
    /// p05 left. The repair restores both.
    @Test func aRepairUsesAnotherVolumeChoiceWhenTheFirstIsSingular() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let urls = try makeFiles(24, in: folder)
        #expect(
            await create("set.par", files: urls, volumes: 5, in: folder) == .createdSuccessfully)
        for name in ["set.p02", "set.p03"] {
            try FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
        try FileManager.default.removeItem(at: urls[6])
        try FileManager.default.removeItem(at: urls[23])

        let events = try await run(anchor: "set.par", in: folder, autoRepair: true)
        #expect(finalStatus(events) == .restoredSuccessfully)
        #expect(try Data(contentsOf: urls[6]) == Data([6, 0x01]))
        #expect(try Data(contentsOf: urls[23]) == Data([23, 0x01]))
    }

    /// Missing files 7 and 24 with volumes all ≡ 1 (mod 3): 7³ = 24³ in GF(2⁸), so every pair
    /// of these volumes is singular for them. Volume 2 pairs with any of them.
    static let singularVolumes = Array(stride(from: 1, through: 253, by: 3))

    /// The search for a solvable volume choice stops at its bound, and says so: the only
    /// solvable pair here is the 85th choice in order.
    @Test func theVolumeSearchStopsAtItsBound() {
        let missing = [7, 24]
        let volumes = Self.singularVolumes + [2]
        #expect(volumes.count == 86)
        #expect(
            Par1RS.solvableVolumes(missing: missing, available: volumes, maxChoices: 84)
                == .stoppedAtCap(tried: 84))
        #expect(
            Par1RS.solvableVolumes(missing: missing, available: volumes, maxChoices: 85)
                == .found([1, 2]))
        // All 3,570 pairs of the singular volumes, tried to the end.
        #expect(
            Par1RS.solvableVolumes(
                missing: missing, available: Self.singularVolumes, maxChoices: 10_000)
                == .exhausted(tried: 3570))
        // The default bound stops well short of that.
        #expect(
            Par1RS.solvableVolumes(missing: missing, available: Self.singularVolumes)
                == .stoppedAtCap(tried: Par1RS.maxVolumeChoices))
        // The decoder agrees.
        let intact = (1...24).filter { !missing.contains($0) }
        var search: Par1RS.VolumeSearch?
        #expect(
            Par1RS.Decoder(
                missing: missing, intact: intact, availableVolumes: volumes, fileCount: 24,
                maxChoices: 84, search: &search) == nil)
        #expect(search == .stoppedAtCap(tried: 84))
        #expect(
            Par1RS.Decoder(
                missing: missing, intact: intact, availableVolumes: volumes, fileCount: 24,
                maxChoices: 85, search: &search) != nil)
        #expect(search == .found([1, 2]))
    }

    /// A run whose search stopped at its bound says how many combinations it tried, rather
    /// than calling the damage unsolvable.
    @Test func aRunWhoseVolumeSearchStoppedSaysSo() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        // 24 two-byte files; numbers 7 and 24 are missing.
        let files = (1...24).map { entry(String(format: "f%02d.bin", $0), Data([UInt8($0), 1])) }
        for (index, file) in files.enumerated() where ![6, 23].contains(index) {
            try Data([UInt8(index + 1), 1]).write(to: folder.appendingPathComponent(file.name))
        }
        try Par1Builder.archive(files: files).write(to: folder.appendingPathComponent("set.par"))
        for volume in Self.singularVolumes {
            try Par1Builder.archive(files: files, volumeNumber: UInt64(volume), comment: "x")
                .write(
                    to: folder.appendingPathComponent(
                        String(format: "set.v%03d.p%02d", volume, volume % 100)))
        }

        let events = try await run(anchor: "set.par", in: folder, autoRepair: false)
        #expect(finalStatus(events) == .cannotRestore)
        #expect(
            logs(events).contains {
                $0.contains("tried \(Par1RS.maxVolumeChoices) combinations")
                    && $0.contains("stopped there")
            })
    }

    // MARK: - Logging and odd files

    /// A repair that cannot write in the folder stops before it moves anything, and its log
    /// claims no move.
    @Test(.enabled(if: notRoot, "permissions do not apply to root"))
    func aRepairThatCannotWriteMovesNothingAndSaysSo() async throws {
        let folder = try stage("five-files")
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: folder)
        }
        let target = folder.appendingPathComponent("three.dat")
        var damaged = try Data(contentsOf: target)
        damaged[5] ^= 0xFF
        try damaged.write(to: target)
        let before = try contents(of: folder)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)

        let events = try await run(anchor: "fivefiles.par", in: folder, autoRepair: true)
        // A valid set that cannot be written to is a failed repair, with the reason — not
        // an invalid set.
        #expect(finalStatus(events) == .cannotRestore)
        #expect(
            logs(events).contains {
                $0.contains("could not finish")
                    && $0.contains("does not have permission to write in this folder")
                    && $0.contains("Nothing in the folder was changed")
            })
        #expect(
            failure(events)
                == .engine(
                    code: 6, message: "ModernPAR does not have permission to write in this folder"))
        #expect(!logs(events).contains { $0.contains("aside") })
        #expect(try contents(of: folder) == before)
        #expect(try Data(contentsOf: target) == damaged)
    }

    /// A protected file reached through a symbolic link is checked through the link.
    @Test func aSymlinkedDataFileIsCheckedThroughTheLink() async throws {
        let folder = try stage("five-files")
        defer { try? FileManager.default.removeItem(at: folder) }
        let elsewhere = try scratch()
        defer { try? FileManager.default.removeItem(at: elsewhere) }
        let real = elsewhere.appendingPathComponent("two.dat")
        try FileManager.default.moveItem(at: folder.appendingPathComponent("two.dat"), to: real)
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("two.dat"), withDestinationURL: real)

        let events = try await run(anchor: "fivefiles.par", in: folder, autoRepair: false)
        #expect(finalStatus(events) == .allFilesOK)
    }

    /// A damaged file behind a link is rebuilt beside it: the link moves aside, and the file
    /// it points to is never written through.
    @Test func aDamagedSymlinkedFileIsRebuiltWithoutWritingThroughTheLink() async throws {
        let folder = try stage("five-files")
        defer { try? FileManager.default.removeItem(at: folder) }
        let elsewhere = try scratch()
        defer { try? FileManager.default.removeItem(at: elsewhere) }
        let name = folder.appendingPathComponent("two.dat")
        let original = try Data(contentsOf: name)
        var damaged = original
        damaged[3] ^= 0xFF
        let real = elsewhere.appendingPathComponent("two.dat")
        try damaged.write(to: real)
        try FileManager.default.removeItem(at: name)
        try FileManager.default.createSymbolicLink(at: name, withDestinationURL: real)

        let events = try await run(anchor: "fivefiles.par", in: folder, autoRepair: true)
        #expect(finalStatus(events) == .restoredSuccessfully)
        #expect(try Data(contentsOf: name) == original)
        let attributes = try FileManager.default.attributesOfItem(atPath: name.path)
        #expect(attributes[.type] as? FileAttributeType == .typeRegular)
        let backup = folder.appendingPathComponent("two.dat.1").path
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: backup) == real.path)
        #expect(try Data(contentsOf: real) == damaged)
    }

    /// One protected file that cannot be read is reported as damaged; the rest of the set
    /// is still checked.
    @Test(.enabled(if: notRoot, "permissions do not apply to root"))
    func anUnreadableDataFileDoesNotStopTheVerify() async throws {
        let folder = try stage("five-files")
        let target = folder.appendingPathComponent("four.dat")
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o644], ofItemAtPath: target.path)
            try? FileManager.default.removeItem(at: folder)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: target.path)

        let original = try Data(
            contentsOf: Self.fixtures.appendingPathComponent("five-files/four.dat"))

        let events = try await run(anchor: "fivefiles.par", in: folder, autoRepair: false)
        #expect(finalStatus(events) == .repairNeeded)
        #expect(
            logs(events).contains { $0.contains("four.dat") && $0.contains("could not be read") })

        // A repair rebuilds it, keeping the unreadable original as a backup.
        let backup = folder.appendingPathComponent("four.dat.1")
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o644], ofItemAtPath: backup.path)
        }
        let repaired = try await run(anchor: "fivefiles.par", in: folder, autoRepair: true)
        #expect(finalStatus(repaired) == .restoredSuccessfully)
        #expect(try Data(contentsOf: target) == original)
        #expect(FileManager.default.fileExists(atPath: backup.path))
    }

    // MARK: - Create

    /// A source rewritten between the hash pass and the parity pass would leave a set that
    /// does not match it: the create fails and keeps nothing.
    @Test(arguments: [false, true])
    func aSourceChangingDuringCreateFailsIt(grows: Bool) async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let urls = try makeFiles(3, in: folder)
        let victim = urls[1]
        let engine = Par1CreateEngine(
            openFileBudget: nil,
            hooks: Par1TestHooks(afterHashing: {
                try? (grows ? Data([1, 0x01, 0x02]) : Data([0x77, 0x01])).write(to: victim)
            }))
        let request = CreateRequest(
            parFile: folder.appendingPathComponent("set.par"), files: urls,
            options: CreateOptions(),
            folderBookmark: try? ScopedAccess.bookmark(for: folder), par1VolumeCount: 1)
        var events: [EngineEvent] = []
        for await event in engine.create(request) { events.append(event) }

        #expect(finalStatus(events) == .createFailed)
        #expect(logs(events).contains { $0.contains("“f001.bin” changed while the set") })
        #expect(try contents(of: folder) == ["f000.bin", "f001.bin", "f002.bin"])
    }

    /// A volume that does not hold on disk what was written to it fails the create, and
    /// nothing is kept.
    @Test func aVolumeTheDiskDidNotKeepFailsTheCreate() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let urls = try makeFiles(3, in: folder)
        let engine = Par1CreateEngine(
            openFileBudget: nil,
            hooks: Par1TestHooks(beforeFinishingVolume: { url in
                guard url.pathExtension == "p02" else { return }
                if let handle = try? FileHandle(forWritingTo: url) {
                    try? handle.truncate(atOffset: 0x70)
                    try? handle.close()
                }
            }))
        let status = await create("set.par", files: urls, volumes: 2, in: folder, engine: engine)
        #expect(status == .createFailed)
        #expect(try contents(of: folder) == ["f000.bin", "f001.bin", "f002.bin"])
    }

    // MARK: - Writes the disk did not keep

    /// A rebuilt file is read back before it is trusted: one that does not
    /// hold what was written is never put in place, and the folder stays as it was.
    @Test func aRebuildTheDiskDidNotKeepIsNeverPutInPlace() async throws {
        let folder = try stage("five-files")
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appendingPathComponent("three.dat")
        var damaged = try Data(contentsOf: target)
        damaged[5] ^= 0xFF
        try damaged.write(to: target)
        let before = try contents(of: folder)

        let engine = Par1Engine(
            openFileBudget: nil,
            hooks: Par1TestHooks(beforeCheckingRebuild: { url in
                guard let handle = try? FileHandle(forUpdating: url) else { return }
                defer { try? handle.close() }
                try? handle.seek(toOffset: 0)
                let first = (try? handle.read(upToCount: 1)) ?? Data([0])
                try? handle.seek(toOffset: 0)
                try? handle.write(contentsOf: Data([first[first.startIndex] ^ 0xFF]))
            }))
        let events = try await run(
            anchor: "fivefiles.par", in: folder, autoRepair: true, engine: engine)

        #expect(finalStatus(events) == .cannotRestore)
        #expect(logs(events).contains { $0.contains("Nothing in the folder was changed") })
        #expect(try contents(of: folder) == before)
        #expect(try Data(contentsOf: target) == damaged)
    }

    // MARK: - Long names and commit failures

    /// A damaged file whose name is as long as the disk allows is still repaired; the
    /// damaged copy moved aside gets a backup name shortened to fit.
    @Test func aDamagedFileWithTheLongestNameIsRepaired() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let longName = String(repeating: "n", count: 251) + ".dat"
        #expect(longName.utf8.count == 255)
        let urls = try makeFiles(2, in: folder)
        let long = folder.appendingPathComponent(longName)
        let original = Data([0x51, 0x52])
        try original.write(to: long)
        #expect(
            await create("set.par", files: urls + [long], volumes: 1, in: folder)
                == .createdSuccessfully)
        try Data([0, 0]).write(to: long)

        let events = try await run(anchor: "set.par", in: folder, autoRepair: true)
        #expect(finalStatus(events) == .restoredSuccessfully)
        #expect(try Data(contentsOf: long) == original)
        let backup = String(repeating: "n", count: 251) + ".d.1"
        #expect(try Data(contentsOf: folder.appendingPathComponent(backup)) == Data([0, 0]))
    }

    /// A roster name longer than any file name on the disk is refused before the folder is
    /// touched.
    @Test func aNameTooLongForTheDiskIsRefusedBeforeAnythingChanges() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let present = Data([0x41, 0x42])
        try present.write(to: folder.appendingPathComponent("a.bin"))
        let longName = String(repeating: "q", count: 300)
        // Volume 1 is the XOR of both files: "x" (78 00) = 41 42 ^ 39 42.
        try writeSet([entry("a.bin", present), entry(longName, Data([0x39, 0x42]))], in: folder)
        let before = try contents(of: folder)

        let events = try await run(anchor: "set.par", in: folder, autoRepair: true)
        #expect(finalStatus(events) == .cannotRestore)
        #expect(logs(events).contains { $0.contains("longer than a file name on this disk") })
        #expect(logs(events).contains { $0.contains("Nothing in the folder was changed") })
        #expect(try contents(of: folder) == before)
    }

    /// A rebuilt file that cannot be put in place after its damaged original was moved
    /// aside — and whose original cannot go back — is kept beside it under a visible name.
    /// The other damaged file, not reached yet, is left as it was.
    @Test func aRebuildThatCannotBePlacedIsKept() async throws {
        let folder = try stage("five-files")
        defer { try? FileManager.default.removeItem(at: folder) }
        var damaged: [String: Data] = [:]
        var originals: [String: Data] = [:]
        for name in ["two.dat", "four.dat"] {
            let url = folder.appendingPathComponent(name)
            originals[name] = try Data(contentsOf: url)
            var data = originals[name]!
            data[3] ^= 0xFF
            try data.write(to: url)
            damaged[name] = data
        }
        // Something takes the name back the moment the damaged file has moved aside.
        let engine = Par1Engine(
            openFileBudget: nil,
            hooks: Par1TestHooks(beforePlacingRebuild: { url in
                try? Data("squatter".utf8).write(to: url)
            }))
        let events = try await run(
            anchor: "fivefiles.par", in: folder, autoRepair: true, engine: engine)

        #expect(finalStatus(events) == .cannotRestore)
        #expect(logs(events).contains { $0.contains("stopped part way") })
        let first = try #require(
            ["two.dat", "four.dat"].first {
                FileManager.default.fileExists(
                    atPath: folder.appendingPathComponent("\($0).restored").path)
            })
        let second = first == "two.dat" ? "four.dat" : "two.dat"
        #expect(
            try Data(contentsOf: folder.appendingPathComponent("\(first).restored"))
                == originals[first])
        #expect(try Data(contentsOf: folder.appendingPathComponent("\(first).1")) == damaged[first])
        #expect(try Data(contentsOf: folder.appendingPathComponent(second)) == damaged[second])
        #expect(try !contents(of: folder).contains { $0.hasPrefix(".modernpar-recover-") })
    }

    /// When the damaged original can go back, it does, and the folder holds what it held.
    @Test func aRebuildThatCannotBePlacedPutsTheOriginalBack() async throws {
        let folder = try stage("five-files")
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appendingPathComponent("three.dat")
        var damaged = try Data(contentsOf: target)
        damaged[5] ^= 0xFF
        try damaged.write(to: target)
        let before = try contents(of: folder)
        // The rebuilt file disappears before it can move in.
        let engine = Par1Engine(
            openFileBudget: nil,
            hooks: Par1TestHooks(beforePlacingRebuild: { url in
                let names =
                    (try? FileManager.default.contentsOfDirectory(
                        atPath: url.deletingLastPathComponent().path)) ?? []
                for name in names where name.hasPrefix(".modernpar-recover-") {
                    try? FileManager.default.removeItem(
                        at: url.deletingLastPathComponent().appendingPathComponent(name))
                }
            }))
        let events = try await run(
            anchor: "fivefiles.par", in: folder, autoRepair: true, engine: engine)

        #expect(finalStatus(events) == .cannotRestore)
        #expect(logs(events).contains { $0.contains("Put the damaged \"three.dat\" back") })
        #expect(try contents(of: folder) == before)
        #expect(try Data(contentsOf: target) == damaged)
    }

    // MARK: - Left-over temporaries

    /// Leaves a file in `folder` with `contents`, its dates two hours back unless `old` is
    /// false.
    func leave(
        _ name: String, in folder: URL, contents: Data = Data(repeating: 7, count: 64),
        old: Bool = true
    ) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try contents.write(to: url)
        if old {
            let twoHoursAgo = Date().addingTimeInterval(-7200)
            try FileManager.default.setAttributes(
                [.creationDate: twoHoursAgo, .modificationDate: twoHoursAgo],
                ofItemAtPath: url.path)
        }
        return url
    }

    /// A run that may repair first removes the hidden files an earlier repair left when it
    /// was stopped — but never one a run is still writing (in this process, or locked by
    /// another), one touched in the last hour, a complete copy of a file of the set, a file
    /// the set lists, or anything that only looks like one.
    @Test func aRepairRunSweepsOnlyIncompleteLeftovers() async throws {
        let folder = try stage("five-files")
        defer { try? FileManager.default.removeItem(at: folder) }
        let manager = FileManager.default
        let prefix = Par1RecoveryTemps.prefix
        let stale = try leave(prefix + "0A1B2C3D", in: folder)
        let staleToo = try leave(prefix + "0A1B2C3E", in: folder)
        let recent = try leave(prefix + "11111111", in: folder, old: false)
        let lookalike = try leave(prefix + "short", in: folder)
        let notHex = try leave(prefix + "ABCDEF.1", in: folder)
        let live = Par1RecoveryTemps.make(beside: folder.appendingPathComponent("one.dat"))
        defer { Par1RecoveryTemps.release(live) }
        _ = try leave(live.lastPathComponent, in: folder)
        // Locked as another ModernPAR process locks the temporaries it is writing.
        let lockedElsewhere = try leave(prefix + "22222222", in: folder)
        let fd = try #require(Par1RecoveryTemps.lock(lockedElsewhere))
        defer { close(fd) }
        // A complete rebuild of a file the set lists, left by a commit that stopped.
        let complete = try leave(
            prefix + "33333333", in: folder,
            contents: try Data(contentsOf: folder.appendingPathComponent("two.dat")))
        let staleFolder = folder.appendingPathComponent(prefix + "44444444")
        try manager.createDirectory(at: staleFolder, withIntermediateDirectories: false)

        // A verify changes nothing in the folder, leftovers included.
        let verify = try await run(anchor: "fivefiles.par", in: folder, autoRepair: false)
        #expect(finalStatus(verify) == .allFilesOK)
        #expect(manager.fileExists(atPath: stale.path))

        let events = try await run(anchor: "fivefiles.par", in: folder, autoRepair: true)
        #expect(finalStatus(events) == .allFilesOK)
        #expect(logs(events).contains { $0.contains("Removed 2 unfinished files") })
        #expect(
            logs(events).contains {
                $0.contains("complete rebuilt copy of \"two.dat\"") && $0.contains("kept")
            })
        #expect(!manager.fileExists(atPath: stale.path))
        #expect(!manager.fileExists(atPath: staleToo.path))
        for kept in [recent, lookalike, notHex, live, lockedElsewhere, complete, staleFolder] {
            #expect(manager.fileExists(atPath: kept.path), "\(kept.lastPathComponent)")
        }
    }

    /// A complete rebuild an earlier repair left hidden is used: the missing file is put
    /// back from it by a rename, without rebuilding anything.
    @Test func aCompleteLeftoverRebuildIsUsed() async throws {
        let folder = try stage("five-files")
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appendingPathComponent("two.dat")
        let original = try Data(contentsOf: target)
        try FileManager.default.removeItem(at: target)
        _ = try leave(Par1RecoveryTemps.prefix + "5A5A5A5A", in: folder, contents: original)

        let events = try await run(anchor: "fivefiles.par", in: folder, autoRepair: true)
        #expect(finalStatus(events) == .allFilesOKWithRenames)
        #expect(try Data(contentsOf: target) == original)
        #expect(try !contents(of: folder).contains { $0.hasPrefix(Par1RecoveryTemps.prefix) })
    }

    /// A backup name never takes the name of a file the set lists, even a missing one, and
    /// never looks like a repair's temporary file.
    @Test func backupNamesAvoidTheSetsNamesAndTheTemporaryPattern() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        // "a" is protected (volume 1 is a plain XOR, so its data is "x" = 78 00); "a.1" is
        // listed for reference only, and missing.
        try Data([0, 0]).write(to: folder.appendingPathComponent("a"))
        try writeSet(
            [entry("a", Data([0x78, 0x00])), entry("a.1", Data([1, 2]), status: 0)], in: folder)

        let events = try await run(anchor: "set.par", in: folder, autoRepair: true)
        #expect(try Data(contentsOf: folder.appendingPathComponent("a")) == Data([0x78, 0x00]))
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("a.1").path))
        #expect(try Data(contentsOf: folder.appendingPathComponent("a.2")) == Data([0, 0]))
        #expect(logs(events).contains { $0.contains("aside as \"a.2\"") })

        var planner = Par1NamePlanner(folder: folder, reserving: [])
        for name in [Par1RecoveryTemps.prefix + "ABCDEF", Par1RecoveryTemps.prefix + "ABCDEF12"] {
            #expect(!Par1RecoveryTemps.isTemporaryName(planner.backupName(for: name)))
            #expect(!Par1RecoveryTemps.isTemporaryName(planner.keptName(for: name)))
        }
    }

    /// The disk decides whether a name fits: one that exists does, and one the disk refuses
    /// does not.
    @Test func whetherANameFitsIsAskedOfTheDisk() throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let planner = Par1NamePlanner(folder: folder, reserving: [])
        try Data([1]).write(to: folder.appendingPathComponent("here.txt"))
        #expect(planner.fits("here.txt"))
        #expect(planner.fits("not-yet.txt"))
        #expect(!planner.fits(String(repeating: "z", count: 300)))
    }

    /// Moving into place never replaces what has the name, and moves when it is free.
    @Test func movesIntoPlaceNeverReplace() throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source")
        let destination = folder.appendingPathComponent("destination")
        try Data("new".utf8).write(to: source)
        try Data("theirs".utf8).write(to: destination)
        #expect(throws: (any Error).self) { try Par1Disk.moveExclusively(source, to: destination) }
        #expect(try Data(contentsOf: destination) == Data("theirs".utf8))
        #expect(try Data(contentsOf: source) == Data("new".utf8))
        try FileManager.default.removeItem(at: destination)
        try Par1Disk.moveExclusively(source, to: destination)
        #expect(try Data(contentsOf: destination) == Data("new".utf8))
    }

    /// A commit that stops after placing one rebuilt file says changes were made, and that
    /// file's row shows it restored; the file not reached keeps its damaged state.
    @Test func aPartialCommitReportsEachFileTruly() async throws {
        let folder = try stage("five-files")
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["two.dat", "four.dat"] {
            let url = folder.appendingPathComponent(name)
            var data = try Data(contentsOf: url)
            data[3] ^= 0xFF
            try data.write(to: url)
        }
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let engine = Par1Engine(
            openFileBudget: nil,
            hooks: Par1TestHooks(beforePlacingRebuild: { url in
                if calls.withLock({
                    $0 += 1
                    return $0
                }) == 2 {
                    try? Data("squatter".utf8).write(to: url)
                }
            }))
        let events = try await run(
            anchor: "fivefiles.par", in: folder, autoRepair: true, engine: engine)
        #expect(finalStatus(events) == .cannotRestore)
        #expect(logs(events).contains { $0.contains("stopped part way") })
        let recovered = events.filter {
            if case .fileStatusChanged(_, .recovered) = $0 { return true } else { return false }
        }
        #expect(recovered.count == 1)
    }

    /// A first move that fails, with the original put back, leaves nothing changed — and the
    /// log says so.
    @Test func aCommitThatChangesNothingSaysSo() async throws {
        let folder = try stage("five-files")
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appendingPathComponent("three.dat")
        var damaged = try Data(contentsOf: target)
        damaged[5] ^= 0xFF
        try damaged.write(to: target)
        let engine = Par1Engine(
            openFileBudget: nil,
            hooks: Par1TestHooks(beforePlacingRebuild: { url in
                let folder = url.deletingLastPathComponent()
                for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path))
                    ?? []
                where Par1RecoveryTemps.isTemporaryName(name) {
                    try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
                }
            }))
        let events = try await run(
            anchor: "fivefiles.par", in: folder, autoRepair: true, engine: engine)
        #expect(logs(events).contains { $0.contains("Nothing in the folder was changed") })
        #expect(!logs(events).contains { $0.contains("The changes listed above were made") })
    }

    /// A rename that is never made does not leave its row saying the file was renamed.
    @Test func aRenameNotMadeIsNotShownAsMade() async throws {
        let folder = try stage("five-files")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.moveItem(
            at: folder.appendingPathComponent("one.dat"),
            to: folder.appendingPathComponent("misnamed.bin"))
        let target = folder.appendingPathComponent("three.dat")
        var damaged = try Data(contentsOf: target)
        damaged[5] ^= 0xFF
        try damaged.write(to: target)
        // The rebuild fails its check, so the run ends before the commit.
        let engine = Par1Engine(
            openFileBudget: nil,
            hooks: Par1TestHooks(beforeCheckingRebuild: { url in
                guard let handle = try? FileHandle(forUpdating: url) else { return }
                defer { try? handle.close() }
                try? handle.write(contentsOf: Data([0xAB]))
            }))
        let events = try await run(
            anchor: "fivefiles.par", in: folder, autoRepair: true, engine: engine)
        var rows: [FileEntry] = []
        for case .filesDiscovered(let entries) in events { rows = entries }
        let one = try #require(rows.first { $0.name == "one.dat" })
        var last: FileStatus?
        for case .fileStatusChanged(let id, let status) in events where id == one.id {
            last = status
        }
        #expect(last == .recoverableMissing)
        #expect(
            FileManager.default.fileExists(
                atPath: folder.appendingPathComponent("misnamed.bin").path))
    }

    /// The volume's "case-sensitive" answer is believed only for a local APFS or HFS+ disk.
    @Test func caseSensitivityIsTrustedOnlyForLocalKnownFormats() {
        #expect(Par1FolderNames.trustsCaseSensitivity(flag: true, isLocal: true, typeName: "apfs"))
        #expect(Par1FolderNames.trustsCaseSensitivity(flag: true, isLocal: true, typeName: "hfs"))
        #expect(
            !Par1FolderNames.trustsCaseSensitivity(flag: true, isLocal: false, typeName: "apfs"))
        #expect(!Par1FolderNames.trustsCaseSensitivity(flag: true, isLocal: false, typeName: "nfs"))
        #expect(
            !Par1FolderNames.trustsCaseSensitivity(flag: true, isLocal: false, typeName: "smbfs"))
        #expect(
            !Par1FolderNames.trustsCaseSensitivity(flag: true, isLocal: true, typeName: "exfat"))
        #expect(
            !Par1FolderNames.trustsCaseSensitivity(flag: false, isLocal: true, typeName: "apfs"))
        #expect(!Par1FolderNames.trustsCaseSensitivity(flag: nil, isLocal: nil, typeName: nil))
    }

    /// File errors quote the file's name as it is (a text-direction control included); in
    /// the log it is escaped.
    @Test(.enabled(if: notRoot, "permissions do not apply to root"))
    func fileErrorsInTheLogEscapeNames() async throws {
        let folder = try scratch()
        let odd = folder.appendingPathComponent("odd\u{202E}txt.dat")
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o644], ofItemAtPath: odd.path)
            try? FileManager.default.removeItem(at: folder)
        }
        let urls = try makeFiles(2, in: folder)
        try Data([0x61, 0x62]).write(to: odd)
        #expect(
            await create("set.par", files: urls + [odd], volumes: 1, in: folder)
                == .createdSuccessfully)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: odd.path)

        let events = try await run(anchor: "set.par", in: folder, autoRepair: false)
        #expect(logs(events).contains { $0.contains("could not be read") })
        #expect(logs(events).allSatisfy { !$0.unicodeScalars.contains("\u{202E}") })
    }

    // MARK: - Names in the log

    /// A name with a line break or a text-reordering control shows in the log as an escape:
    /// it can neither split a line nor pass for another one.
    @Test func namesWithLineBreaksStayOnOneLogLine() async throws {
        #expect("a\nb".par1Shown == "a\\u{A}b")
        #expect("x\u{202E}gpj.exe".par1Shown == "x\\u{202E}gpj.exe")
        #expect("caf\u{E9} \u{1F600}.txt".par1Shown == "caf\u{E9} \u{1F600}.txt")

        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let name = "two\nRestored \"fake.dat\"."
        let urls = try makeFiles(2, in: folder)
        let odd = folder.appendingPathComponent(name)
        try Data([0x61, 0x62]).write(to: odd)
        #expect(
            await create("set.par", files: urls + [odd], volumes: 1, in: folder)
                == .createdSuccessfully)
        try FileManager.default.removeItem(at: odd)

        let events = try await run(anchor: "set.par", in: folder, autoRepair: true)
        #expect(finalStatus(events) == .restoredSuccessfully)
        #expect(try Data(contentsOf: odd) == Data([0x61, 0x62]))
        #expect(logs(events).allSatisfy { !$0.contains("\n") })
        #expect(logs(events).contains("Restored \"two\\u{A}Restored \"fake.dat\".\"."))
    }
}
