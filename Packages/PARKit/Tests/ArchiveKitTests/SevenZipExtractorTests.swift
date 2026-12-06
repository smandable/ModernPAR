import CryptoKit
import Foundation
import ModernPARCore
import Testing

@testable import ArchiveKit

/// Protocol-level tests for 7z extraction (`SevenZipExtractor` on the shared libarchive
/// engine): every codec bsdtar writes, branch filters, solid and non-solid layouts, splits,
/// truncation, encrypted archives (refused before anything is unpacked), methods libarchive
/// lacks, hostile names and links, and "Keep incorrectly expanded files". Output is compared
/// byte for byte (SHA-256). Fixture recipes in Fixtures/7z/README.md.
struct SevenZipExtractorTests {

    static let fixtureDir = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/7z")

    /// SHA-256 of the files in the bsdtar fixtures' tree.
    static let treeDigests: [String: String] = [
        "a.txt": "30f3da1996156e32db947056998e23e48579e9062e0ce0ccf6fc4fe1263fd800",
        "sub/rand.bin": "9304efb8328ea00ee8e0fe042b7e580617a34cea78c11350772e0a17dc404671",
        "sub/deeper/text.txt": "db0c40d342cad8a9d38280704a884c6045f11981cff2ad1d2c61bdc1e2ca7ddf",
        "Ünïcødé — 日本語.txt": "f682a5ef26796a5f98678d3a028d07c8853e6c5fc01005b55bd95852d00fc917",
        "empty.bin": "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
    ]

    /// SHA-256 of the files in the hand-built fixtures.
    static let handBuiltDigests: [String: String] = [
        "dir/code.bin": "c56395b88f2166d8593c6de27bc365f8597de2cc9096355415abaf98f6967eb8",
        "dir/notes.txt": "92333d45ba08d8944acdddded5485257288ab2a3126908d8b00ed131b7307a3c",
        "empty.txt": "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
    ]

    private func stage(_ names: [String]) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("7z-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for name in names {
            try FileManager.default.copyItem(
                at: Self.fixtureDir.appendingPathComponent(name),
                to: dir.appendingPathComponent(name))
        }
        return dir
    }

    private func route(anchor: URL, folder: URL) throws -> SessionRoute {
        SessionRoute(
            mode: .extractArchive,
            folderBookmark: try? ScopedAccess.bookmark(for: folder),
            anchorBookmark: try ScopedAccess.bookmark(for: anchor))
    }

    private func run(
        _ anchorName: String, in folder: URL,
        password: CountingPasswordProvider = CountingPasswordProvider("unused"),
        conflicts: ConflictPolicy = .cancel,
        keepBroken: Bool = false
    ) async throws -> [EngineEvent] {
        let stream = SevenZipExtractor().extract(
            try route(anchor: folder.appendingPathComponent(anchorName), folder: folder),
            options: ExtractOptions(keepBrokenFiles: keepBroken),
            password: password,
            conflicts: AutoConflictResolver(conflicts))
        var events: [EngineEvent] = []
        for await event in stream { events.append(event) }
        return events
    }

    private func runFixture(
        _ archive: String, password: CountingPasswordProvider = CountingPasswordProvider("unused"),
        keepBroken: Bool = false
    ) async throws -> (events: [EngineEvent], folder: URL) {
        let folder = try stage([archive])
        let events = try await run(
            archive, in: folder, password: password, keepBroken: keepBroken)
        return (events, folder)
    }

    private func finalResult(_ events: [EngineEvent]) -> Result<OperationSummary, EngineError>? {
        for event in events.reversed() {
            if case .finished(let result) = event { return result }
        }
        return nil
    }

    private func finalError(_ events: [EngineEvent]) -> EngineError? {
        if case .failure(let error)? = finalResult(events) { return error }
        return nil
    }

    private func summary(_ events: [EngineEvent]) -> OperationSummary? {
        if case .success(let summary)? = finalResult(events) { return summary }
        return nil
    }

    private func placed(_ events: [EngineEvent]) -> URL? {
        for event in events {
            if case .extractionPlaced(let url) = event { return url }
        }
        return nil
    }

    private func logs(_ events: [EngineEvent]) -> [String] {
        events.compactMap { if case .logLine(let line) = $0 { line } else { nil } }
    }

    /// Every file row in list order with its last status (rows can share a name).
    private func rowStatuses(_ events: [EngineEvent]) -> [(name: String, status: FileStatus)] {
        var rows: [FileEntry] = []
        var last: [UUID: FileStatus] = [:]
        for event in events {
            switch event {
            case .filesDiscovered(let found): rows += found
            case .fileStatusChanged(let id, let status): last[id] = status
            default: break
            }
        }
        return rows.map { ($0.name, last[$0.id] ?? $0.status) }
    }

    private func contents(of folder: URL) -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return Set(names.map { $0.precomposedStringWithCanonicalMapping })
    }

    private func digest(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func expectDigests(_ expected: [String: String], under root: URL) {
        for (path, sha) in expected {
            #expect(digest(root.appendingPathComponent(path)) == sha, "content of \(path)")
        }
    }

    private func isDirectory(_ url: URL) -> Bool {
        var flag: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &flag)
            && flag.boolValue
    }

    /// Nothing but the inputs is left in the folder: no output, no staging.
    private func expectUntouched(_ folder: URL, inputs: Set<String>) {
        #expect(contents(of: folder) == inputs, "left behind: \(contents(of: folder))")
    }

    // MARK: - Codecs, solid archives, layout

    @Test(arguments: ["lzma1", "lzma2", "bzip2", "deflate", "ppmd", "copy"])
    func extractsEveryBsdtarCodecByteForByte(codec: String) async throws {
        let (events, folder) = try await runFixture("\(codec).7z")
        let result = summary(events)
        #expect(
            result?.payloadFullyDelivered == true, "got \(String(describing: finalResult(events)))")
        // Several top-level items → a wrapper folder named after the archive.
        let out = folder.appendingPathComponent(codec)
        #expect(placed(events)?.lastPathComponent == codec)
        expectDigests(Self.treeDigests, under: out)
        #expect(isDirectory(out.appendingPathComponent("emptydir")))
        #expect(
            contents(of: out)
                == ["a.txt", "empty.bin", "emptydir", "sub", "Ünïcødé — 日本語.txt"]
                .reduce(into: Set<String>()) { $0.insert($1.precomposedStringWithCanonicalMapping) }
        )
        // bsdtar's "./" root entry is passed over quietly, not reported as hostile.
        #expect(!logs(events).contains { $0.contains("Refusing entry") })
        expectUntouched(folder, inputs: ["\(codec).7z", codec])
    }

    @Test(arguments: ["bcj-x86", "bcj-arm", "nonsolid"])
    func extractsFilteredAndNonSolidArchives(name: String) async throws {
        let (events, folder) = try await runFixture("\(name).7z")
        #expect(
            summary(events)?.payloadFullyDelivered == true,
            "got \(String(describing: finalResult(events)))")
        expectDigests(Self.handBuiltDigests, under: folder.appendingPathComponent(name))
    }

    /// BCJ2 (four-stream x86 filter) behind LZMA2, from libarchive's own test suite: a
    /// FreeBSD i386 executable, x86exe, 27 328 bytes.
    @Test func extractsBCJ2ByteForByte() async throws {
        let (events, folder) = try await runFixture("libarchive-bcj2-lzma2.7z")
        #expect(
            summary(events)?.payloadFullyDelivered == true,
            "got \(String(describing: finalResult(events)))")
        #expect(placed(events)?.lastPathComponent == "x86exe")
        expectDigests(
            ["x86exe": "9f24006793ce80bfb91dd66d8f65a3241cfc2c24155ec9073856cd450ae46088"],
            under: folder)
    }

    @Test func entriesWithoutAUnixModeAreNotWorldWritable() async throws {
        // The hand-built entries carry Windows attributes only; libarchive gives them 0666.
        let (events, folder) = try await runFixture("nonsolid.7z")
        #expect(summary(events) != nil)
        let file = folder.appendingPathComponent("nonsolid/dir/notes.txt")
        let mode = try #require(
            try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int)
        #expect(mode & 0o022 == 0, "mode \(String(mode, radix: 8))")
    }

    @Test func aSingleTopLevelFileIsPlacedDirectly() async throws {
        let (events, folder) = try await runFixture("single.7z")
        #expect(placed(events)?.lastPathComponent == "single.txt")
        let text = try String(
            contentsOf: folder.appendingPathComponent("single.txt"), encoding: .utf8)
        #expect(text == "just one file\n")
    }

    @Test func keepBothConflictNumbersTheSecondExtraction() async throws {
        let folder = try stage(["lzma2.7z"])
        _ = try await run("lzma2.7z", in: folder)
        let events = try await run("lzma2.7z", in: folder, conflicts: .keepBoth)
        #expect(placed(events)?.lastPathComponent == "lzma2 2")
        expectDigests(Self.treeDigests, under: folder.appendingPathComponent("lzma2 2"))
    }

    // MARK: - Splits

    private static let splitVolumes = ["split.7z.001", "split.7z.002", "split.7z.003"]

    @Test func extractsASplitFromItsFirstVolume() async throws {
        let folder = try stage(Self.splitVolumes)
        let events = try await run("split.7z.001", in: folder)
        #expect(
            summary(events)?.payloadFullyDelivered == true,
            "got \(String(describing: finalResult(events)))")
        #expect(placed(events)?.lastPathComponent == "split")
        expectDigests(Self.treeDigests, under: folder.appendingPathComponent("split"))
        #expect(logs(events).contains { $0.contains("in 3 volumes") })
        // Volumes are never disposed of (zip and 7z archives are left alone).
        #expect(contents(of: folder).isSuperset(of: Set(Self.splitVolumes)))
    }

    @Test func openingALaterVolumeStartsFromTheFirst() async throws {
        let folder = try stage(Self.splitVolumes)
        let events = try await run("split.7z.002", in: folder)
        #expect(summary(events) != nil, "got \(String(describing: finalResult(events)))")
        #expect(logs(events).contains { $0.contains("first volume: split.7z.001") })
        expectDigests(Self.treeDigests, under: folder.appendingPathComponent("split"))
    }

    @Test func aMissingLastVolumeIsNamed() async throws {
        let folder = try stage(Array(Self.splitVolumes.prefix(2)))
        let events = try await run("split.7z.001", in: folder)
        #expect(finalError(events) == .volumeMissing("split.7z.003"))
        expectUntouched(folder, inputs: ["split.7z.001", "split.7z.002"])
    }

    @Test func aMissingFirstVolumeIsNamed() async throws {
        let folder = try stage(Array(Self.splitVolumes.suffix(2)))
        let events = try await run("split.7z.002", in: folder)
        #expect(finalError(events) == .volumeMissing("split.7z.001"))
        expectUntouched(folder, inputs: ["split.7z.002", "split.7z.003"])
    }

    @Test func aShortLastVolumeIsReportedAsIncomplete() async throws {
        let folder = try stage(Self.splitVolumes)
        let last = folder.appendingPathComponent("split.7z.003")
        let data = try Data(contentsOf: last)
        try data.prefix(data.count / 2).write(to: last)
        let events = try await run("split.7z.001", in: folder)
        guard case .engine(let code, let message)? = finalError(events) else {
            Issue.record(
                "expected an engine failure, got \(String(describing: finalResult(events)))")
            return
        }
        #expect(code == 12)
        #expect(message.contains("incomplete") && message.contains("split.7z.003"))
        expectUntouched(folder, inputs: Set(Self.splitVolumes))
    }

    // MARK: - Damage

    @Test func aTruncatedArchiveFailsWithAClearMessageAndNoOutput() async throws {
        let (events, folder) = try await runFixture("truncated.7z")
        guard case .engine(let code, let message)? = finalError(events) else {
            Issue.record(
                "expected an engine failure, got \(String(describing: finalResult(events)))")
            return
        }
        #expect(code == 12)
        #expect(message.contains("incomplete"))
        expectUntouched(folder, inputs: ["truncated.7z"])
    }

    @Test func aNonSevenZipFileIsRejected() async throws {
        let (events, folder) = try await runFixture("not-a-7z.7z")
        #expect(finalError(events) == .engine(code: 13, message: "This is not a valid 7z archive."))
        expectUntouched(folder, inputs: ["not-a-7z.7z"])
    }

    @Test func aHeaderClaimingAbsurdCountsFailsAsDamaged() async throws {
        let (events, folder) = try await runFixture("huge-count.7z")
        guard case .engine(let code, _)? = finalError(events) else {
            Issue.record(
                "expected an engine failure, got \(String(describing: finalResult(events)))")
            return
        }
        #expect(code == 12)
        expectUntouched(folder, inputs: ["huge-count.7z"])
    }

    /// `copy.7z` with one byte flipped inside `sub/rand.bin`'s stored data.
    private func stageCorruptCopy() throws -> URL {
        let folder = try stage(["copy.7z"])
        let url = folder.appendingPathComponent("copy.7z")
        var bytes = try Data(contentsOf: url)
        bytes[200] ^= 0x41
        try bytes.write(to: url)
        return folder
    }

    @Test func aChecksumFailureFailsThatFileAndDeliversTheRest() async throws {
        let folder = try stageCorruptCopy()
        let events = try await run("copy.7z", in: folder)
        #expect(
            finalError(events)
                == .engine(code: 12, message: "The archive data is damaged (checksum failure)."))
        let out = folder.appendingPathComponent("copy")
        #expect(
            !FileManager.default.fileExists(atPath: out.appendingPathComponent("sub/rand.bin").path)
        )
        var intact = Self.treeDigests
        intact["sub/rand.bin"] = nil
        expectDigests(intact, under: out)
    }

    @Test func keepBrokenFilesKeepsTheDamagedFile() async throws {
        let folder = try stageCorruptCopy()
        let events = try await run("copy.7z", in: folder, keepBroken: true)
        #expect(finalError(events) != nil)
        let broken = folder.appendingPathComponent("copy/sub/rand.bin")
        #expect(FileManager.default.fileExists(atPath: broken.path))
        #expect(digest(broken) != Self.treeDigests["sub/rand.bin"])
    }

    // MARK: - An archive that stops being readable part-way

    /// first.txt is complete, second.txt's folder cannot be read, third.txt is never reached:
    /// first.txt is still delivered, the run fails (damaged, or unsupported), and the cut-off
    /// file is removed unless "Keep incorrectly expanded files" is on.
    @Test(arguments: [
        ("damaged-second-folder", Int32(12)),
        ("unsupported-second-folder", LibArchiveEngine.unsupportedCode),
    ])
    func filesFinishedBeforeAFatalErrorAreKept(name: String, code: Int32) async throws {
        for keepBroken in [false, true] {
            let (events, folder) = try await runFixture("\(name).7z", keepBroken: keepBroken)
            defer { try? FileManager.default.removeItem(at: folder) }
            guard case .engine(let gotCode, _)? = finalError(events) else {
                Issue.record("expected a failure, got \(String(describing: finalResult(events)))")
                continue
            }
            #expect(gotCode == code)
            // One file left lands directly; with the cut-off file kept, both go in a folder.
            let out = keepBroken ? folder.appendingPathComponent(name) : folder
            #expect(placed(events)?.lastPathComponent == (keepBroken ? name : "first.txt"))
            #expect(
                try String(contentsOf: out.appendingPathComponent("first.txt"), encoding: .utf8)
                    == String(repeating: "first file, complete\n", count: 40))
            if keepBroken { #expect(contents(of: out) == ["first.txt", "second.txt"]) }
            let statuses = rowStatuses(events)
            #expect(statuses.map(\.name) == ["first.txt", "second.txt", "third.txt"])
            #expect(
                statuses.map(\.status) == [.ok, .unrecoverableCorrupt, .pending], "got \(statuses)")
            #expect(logs(events).contains { $0.contains("were kept") })
            expectUntouched(folder, inputs: ["\(name).7z", keepBroken ? name : "first.txt"])
        }
    }

    // MARK: - Encryption and unsupported methods (refused up front)

    /// The hand-built ones only declare the AES coder; the libarchive ones are real 7-Zip
    /// AES-256 archives (password "password").
    @Test(arguments: [
        "aes-data", "aes-header", "aes-partial", "libarchive-encryption-data",
        "libarchive-encryption-header", "libarchive-encryption-partially",
    ])
    func encryptedArchivesAreRefusedWithoutPromptingOrOutput(name: String) async throws {
        let password = CountingPasswordProvider("password")
        let (events, folder) = try await runFixture("\(name).7z", password: password)
        guard case .engine(let code, let message)? = finalError(events) else {
            Issue.record(
                "expected an engine failure, got \(String(describing: finalResult(events)))")
            return
        }
        #expect(code == LibArchiveEngine.unsupportedCode)
        #expect(message.contains("encrypted") && !message.contains("damaged"))
        #expect(password.prompts == 0, "a 7z run must never prompt")
        // Refused before listing rows or staging anything — the plain file of the partly
        // encrypted archive included.
        #expect(!events.contains { if case .filesDiscovered = $0 { true } else { false } })
        expectUntouched(folder, inputs: ["\(name).7z"])
    }

    /// Data behind the method (found while extracting) or the header itself (found while
    /// listing): either way the code and the wording both say "unsupported".
    @Test(arguments: ["unsupported-method.7z", "unsupported-header.7z"])
    func anUnimplementedMethodIsUnsupportedNotDamaged(name: String) async throws {
        let (events, folder) = try await runFixture(name)
        guard case .engine(let code, let message)? = finalError(events) else {
            Issue.record(
                "expected an engine failure, got \(String(describing: finalResult(events)))")
            return
        }
        #expect(code == LibArchiveEngine.unsupportedCode)
        #expect(message.contains("compression method"))
        expectUntouched(folder, inputs: [name])
    }

    // MARK: - Hostile archives

    @Test func hostileNamesAndLinksAreRefusedAndTheRestExtracts() async throws {
        let (events, folder) = try await runFixture("hostile.7z")
        let result = try #require(summary(events), "got \(String(describing: finalResult(events)))")
        #expect(!result.payloadFullyDelivered)
        let out = folder.appendingPathComponent("hostile")
        #expect(placed(events)?.lastPathComponent == "hostile")
        #expect(contents(of: out) == ["ok.txt", "dup.txt", "safe-link"])
        #expect(
            try String(contentsOf: out.appendingPathComponent("dup.txt"), encoding: .utf8)
                == "twin one\n")
        #expect(
            try FileManager.default.destinationOfSymbolicLink(
                atPath: out.appendingPathComponent("safe-link").path) == "ok.txt")
        let lines = logs(events)
        #expect(
            lines.contains("Refusing entry \"../../escape.txt\" (path escapes the destination)."))
        #expect(
            lines.contains(
                "Refusing entry \".ModernPAR-extract-evil/st.txt\" (path escapes the destination).")
        )
        #expect(lines.contains { $0.contains("dup.txt") && $0.contains("duplicate entry name") })
        #expect(lines.contains { $0.contains("escape-link") && $0.contains("unsafe link") })
        #expect(lines.contains { $0.contains("abs-link") && $0.contains("unsafe link") })
        // Nothing was written outside the folder the archive sits in.
        let parent = folder.deletingLastPathComponent()
        #expect(
            !FileManager.default.fileExists(
                atPath: parent.appendingPathComponent("escape.txt").path))
        #expect(
            !FileManager.default.fileExists(
                atPath: parent.deletingLastPathComponent().appendingPathComponent("escape.txt").path
            ))
        expectUntouched(folder, inputs: ["hostile.7z", "hostile"])
    }

    @Test func absoluteNamesAreReRootedNotHonored() async throws {
        let marker = URL(fileURLWithPath: "/tmp/abs-escape.txt")
        let existedBefore = FileManager.default.fileExists(atPath: marker.path)
        let (events, folder) = try await runFixture("absolute.7z")
        #expect(summary(events) != nil, "got \(String(describing: finalResult(events)))")
        let out = folder.appendingPathComponent("absolute")
        #expect(
            try String(
                contentsOf: out.appendingPathComponent("tmp/abs-escape.txt"), encoding: .utf8)
                == "absolute\n")
        if !existedBefore {
            #expect(!FileManager.default.fileExists(atPath: marker.path))
        }
    }

    @Test func aNameThatIsNotValidUnicodeIsSkippedAndReported() async throws {
        let (events, folder) = try await runFixture("bad-utf16.7z")
        let result = try #require(summary(events), "got \(String(describing: finalResult(events)))")
        // Partial, not silently "complete": the archive still holds the only copy.
        #expect(!result.payloadFullyDelivered)
        let out = folder.appendingPathComponent("bad-utf16")
        #expect(contents(of: out) == ["ok.txt", "after.txt"])
        #expect(
            try String(contentsOf: out.appendingPathComponent("after.txt"), encoding: .utf8)
                == "after\n")
        #expect(logs(events).contains { $0.contains("not valid Unicode") })
    }

    /// The unreadable name is entry 2 and a real file is called "entry 2": the skip must not
    /// land on that file's row, which was delivered.
    @Test func anUnnamedEntryNeverMarksAnotherRow() async throws {
        let (events, folder) = try await runFixture("unnamed-collision.7z")
        let result = try #require(summary(events), "got \(String(describing: finalResult(events)))")
        #expect(!result.payloadFullyDelivered)
        let out = folder.appendingPathComponent("unnamed-collision")
        #expect(contents(of: out) == ["entry 2", "after.txt"])
        let statuses = rowStatuses(events)
        #expect(statuses.map(\.name) == ["entry 2", "after.txt"])
        #expect(statuses.allSatisfy { $0.status == .ok }, "got \(statuses)")
        #expect(!logs(events).contains { $0.contains("\"entry 2\"") })
    }

    /// A long run's staging folder grows older than the sweep's one-hour cutoff while it is
    /// still in use. A second extraction into the same folder must leave it alone, and still
    /// reclaim a genuinely orphaned one.
    @Test func aSecondRunNeverSweepsALiveStagingFolder() async throws {
        let folder = try stage(["single.7z"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let twoHoursAgo = Date(timeIntervalSinceNow: -7200)
        func backdate(_ url: URL) throws {
            var values = URLResourceValues()
            values.creationDate = twoHoursAgo
            var url = url
            try url.setResourceValues(values)
        }

        let live = try ExtractPlacement.makeStaging(in: folder)
        try Data("half done\n".utf8).write(to: live.appendingPathComponent("part.bin"))
        try backdate(live)
        let orphan = folder.appendingPathComponent(ExtractPlacement.stagingPrefix + "orphaned")
        try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: false)
        try backdate(orphan)

        let events = try await run("single.7z", in: folder)
        #expect(summary(events) != nil, "got \(String(describing: finalResult(events)))")
        #expect(
            FileManager.default.fileExists(atPath: live.appendingPathComponent("part.bin").path))
        #expect(!FileManager.default.fileExists(atPath: orphan.path))

        ExtractPlacement.discardStaging(live)
        #expect(!FileManager.default.fileExists(atPath: live.path))
        #expect(!ExtractPlacement.isLive(live))
        expectUntouched(folder, inputs: ["single.7z", "single.txt"])
    }

    // MARK: - Volume helpers

    @Test func volumeNamesAndBaseNames() {
        #expect(SevenZipVolumes.baseName(for: URL(fileURLWithPath: "/x/Movie.7z.001")) == "Movie")
        #expect(SevenZipVolumes.baseName(for: URL(fileURLWithPath: "/x/Movie.7Z")) == "Movie")
        #expect(SevenZipVolumes.baseName(for: URL(fileURLWithPath: "/x/data.001")) == "data")
        #expect(
            SevenZipVolumes.nextVolumeName(after: URL(fileURLWithPath: "/x/Movie.7z.009"))
                == "Movie.7z.010")
    }

    @Test func signatureInspection() throws {
        let folder = try stage(["lzma2.7z", "truncated.7z", "not-a-7z.7z"] + Self.splitVolumes)
        func at(_ name: String) -> URL { folder.appendingPathComponent(name) }
        #expect(SevenZipVolumes.inspect([at("lzma2.7z")]) == .complete)
        #expect(SevenZipVolumes.inspect([at("not-a-7z.7z")]) == .notSevenZip)
        guard case .short(let expected, let actual) = SevenZipVolumes.inspect([at("truncated.7z")])
        else {
            Issue.record("truncated.7z must inspect as short")
            return
        }
        #expect(actual == 10000 && expected > actual)
        #expect(SevenZipVolumes.inspect(Self.splitVolumes.map(at)) == .complete)
        #expect(
            SevenZipVolumes.consecutiveVolumes(from: at("split.7z.001")).map(\.lastPathComponent)
                == Self.splitVolumes)
    }
}
