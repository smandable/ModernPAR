import CryptoKit
import Foundation
import Testing
import zlib

@testable import ModernPARCore

/// The checksum check against real files: intact, damaged, missing, in subfolders,
/// unreadable, through symlinks, and cancelled part-way through a file. Events are collected
/// synchronously from the engine's drive, so nothing here waits on a clock.
struct ChecksumEngineTests {

    /// A scratch folder; remove with `cleanUp`.
    final class Scratch {
        let folder: URL
        init() throws {
            folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("sum-engine-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        @discardableResult
        func write(_ name: String, _ data: Data) throws -> URL {
            let url = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
            return url
        }
        func cleanUp() {
            // Restore modes changed by a test so the folder can be removed.
            if let walker = FileManager.default.enumerator(atPath: folder.path) {
                for case let path as String in walker {
                    chmod(folder.appendingPathComponent(path).path, 0o700)
                }
            }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    static func crc(_ data: Data) -> String {
        let value = data.withUnsafeBytes { raw in
            crc32(0, raw.bindMemory(to: Bytef.self).baseAddress, uInt(raw.count))
        }
        return String(format: "%08X", UInt32(value))
    }

    static func md5(_ data: Data) -> String {
        Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    struct Run {
        var events: [EngineEvent] = []
        var roster: [FileEntry] {
            events.compactMap { if case .filesDiscovered(let rows) = $0 { rows } else { nil } }
                .last ?? []
        }
        /// Each row's last status, by name.
        var statuses: [String: FileStatus] {
            var byID: [UUID: FileStatus] = [:]
            for case .fileStatusChanged(let id, let status) in events { byID[id] = status }
            var result: [String: FileStatus] = [:]
            for row in roster { result[row.name] = byID[row.id] }
            return result
        }
        var docStatus: DocStatus? {
            events.compactMap { if case .docStatusChanged(let s) = $0 { s } else { nil } }.last
        }
        var finished: Result<OperationSummary, EngineError>? {
            events.compactMap { if case .finished(let r) = $0 { r } else { nil } }.last
        }
        var progress: [Double] {
            events.compactMap { if case .overallProgress(let f) = $0 { f } else { nil } }
        }
        var log: [String] {
            events.compactMap { if case .logLine(let l) = $0 { l } else { nil } }
        }
    }

    private func check(
        _ text: String, format: ChecksumFormat, in scratch: Scratch, chunkSize: Int = 1 << 20,
        token: ChecksumCancelToken = ChecksumCancelToken(),
        onEvent: (EngineEvent, ChecksumCancelToken) -> Void = { _, _ in }
    ) throws -> Run {
        let list = try ChecksumFileParser.parse(Data(text.utf8), format: format)
        var run = Run()
        ChecksumEngine.check(
            list, inFolder: scratch.folder, token: token, chunkSize: chunkSize
        ) { event in
            run.events.append(event)
            onEvent(event, token)
        }
        return run
    }

    // MARK: - Outcomes

    @Test func sfvReportsOKDamagedAndMissing() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let good = Data("good data".utf8)
        let bad = Data("bad data".utf8)
        try scratch.write("good.bin", good)
        try scratch.write("bad.bin", bad)
        let text = """
            good.bin \(Self.crc(good))
            bad.bin \(Self.crc(Data("original".utf8)))
            gone.bin 12345678
            """
        let run = try check(text, format: .sfv, in: scratch)
        #expect(run.statuses["good.bin"] == .ok)
        #expect(run.statuses["bad.bin"] == .unrecoverableCorrupt)
        #expect(run.statuses["gone.bin"] == .unrecoverableMissing)
        #expect(run.docStatus == .checksumMismatch(ChecksumTally(damaged: 1, missing: 1)))
        #expect(run.finished == .success(OperationSummary(stillMissing: 1)))
        #expect(run.roster.first { $0.name == "good.bin" }?.sizeBytes == UInt64(good.count))
        #expect(run.log.contains { $0.hasPrefix("Bad checksum: bad.bin") })
        #expect(run.log.contains("Missing: gone.bin"))
        #expect(run.progress.last == 1)
    }

    /// A missing file's size is not known, which the list shows as a dash, not "Zero KB";
    /// an empty file that is there shows its size.
    @Test func aMissingFileHasNoKnownSize() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        try scratch.write("empty.bin", Data())
        let text = """
            empty.bin \(Self.crc(Data()))
            gone.bin 12345678
            """
        let run = try check(text, format: .sfv, in: scratch)
        let gone = try #require(run.roster.first { $0.name == "gone.bin" })
        let empty = try #require(run.roster.first { $0.name == "empty.bin" })
        #expect(!gone.sizeIsKnown)
        #expect(gone.sizeText == "—")
        #expect(empty.sizeIsKnown)
        #expect(empty.sizeText == UInt64(0).formatted(.byteCount(style: .file)))
        #expect(empty.sizeText != "—")
    }

    @Test func md5AllCorrectEndsGreen() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let a = Data(repeating: 7, count: 3 << 20)
        let b = Data()
        try scratch.write("a.bin", a)
        try scratch.write("sub/dir/b.bin", b)
        let text = "\(Self.md5(a))  a.bin\nMD5 (sub\\dir\\b.bin) = \(Self.md5(b))\n"
        let run = try check(text, format: .md5, in: scratch, chunkSize: 1 << 18)
        #expect(run.statuses == ["a.bin": .ok, "sub/dir/b.bin": .ok])
        #expect(run.docStatus == .allFilesOK)
        #expect(run.finished == .success(OperationSummary()))
        #expect(run.log.last == "All 2 files are correct.")
        // Byte-weighted, never backwards, ending at 1.
        #expect(run.progress == run.progress.sorted())
        #expect(run.progress.last == 1)
        #expect(run.progress.count < 2_000)
    }

    /// A line the parser could not read may name a file that was never checked, so it can
    /// never end green (and so never fire post-processing). Comments and blank lines can.
    @Test func linesNotUnderstoodKeepTheResultFromGreen() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let part1 = Data("part one".utf8)
        try scratch.write("movie.part1.rar", part1)
        let crc = Self.crc(part1)
        let longName = String(repeating: "x", count: ChecksumFileParser.maxLineBytes)
        let shapes = [
            "movie.part2.rar 1A2B3C4",  // seven digits
            "movie.part2.rar 1A2B3C4D5",  // nine digits
            "movie.part2.rar 0x1A2B3C4D",
            "movie.part2.rar 1A2B3C4Dzz",
            "movie.part2.rar \(String(repeating: "ab", count: 20))",  // SHA-1
            "\(longName) 1A2B3C4D",
        ]
        for shape in shapes {
            let text = "; comment\n\nmovie.part1.rar \(crc)\n\(shape)\n   \n"
            let run = try check(text, format: .sfv, in: scratch)
            #expect(run.statuses == ["movie.part1.rar": .ok])
            #expect(
                run.docStatus == .checksumMismatch(ChecksumTally(linesNotUnderstood: 1)),
                "\(shape.prefix(40))")
            #expect(run.log.contains { $0.contains("1 line of the checksum file") })
        }
        // A NUL in the checksum field, and an md5 escape coreutils does not write.
        var withNUL = Data("movie.part1.rar \(crc)\nmovie.part2.rar 1A2B".utf8)
        withNUL.append(0)
        withNUL.append(Data("3C4D\n".utf8))
        let list = try ChecksumFileParser.parse(withNUL, format: .sfv)
        var run = Run()
        ChecksumEngine.check(
            list, inFolder: scratch.folder, token: ChecksumCancelToken(), chunkSize: 1 << 20
        ) { run.events.append($0) }
        #expect(run.docStatus == .checksumMismatch(ChecksumTally(linesNotUnderstood: 1)))
        let md5 = try check(
            "\(Self.md5(part1))  movie.part1.rar\n\\\(Self.md5(part1))  a\\tb.rar\n# comment\n",
            format: .md5, in: scratch)
        #expect(md5.docStatus == .checksumMismatch(ChecksumTally(linesNotUnderstood: 1)))
        // Comments and blank lines alone leave it green.
        let clean = try check(
            "; c\n  ; indented\n\n\t\nmovie.part1.rar \(crc)\n", format: .sfv, in: scratch)
        #expect(clean.docStatus == .allFilesOK)
        let cleanMD5 = try check(
            "# c\n; c\n\n\(Self.md5(part1))  movie.part1.rar\n", format: .md5, in: scratch)
        #expect(cleanMD5.docStatus == .allFilesOK)
    }

    @Test func damagedMD5IsReported() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        try scratch.write("a.bin", Data("changed".utf8))
        let run = try check(
            "\(Self.md5(Data("original".utf8))) *a.bin\n", format: .md5, in: scratch)
        #expect(run.statuses["a.bin"] == .unrecoverableCorrupt)
        #expect(run.docStatus == .checksumMismatch(ChecksumTally(damaged: 1)))
    }

    @Test func anUnreadableFileIsNeitherOKNorMissing() throws {
        guard getuid() != 0 else { return }  // root reads everything
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let data = Data("secret".utf8)
        let url = try scratch.write("locked.bin", data)
        chmod(url.path, 0)
        let run = try check("locked.bin \(Self.crc(data))\n", format: .sfv, in: scratch)
        #expect(run.statuses["locked.bin"] == .possibleError)
        #expect(run.docStatus == .checksumMismatch(ChecksumTally(unreadable: 1)))
        #expect(run.log.contains { $0.hasPrefix("Could not read locked.bin") })
    }

    @Test func aFolderOrFIFOUnderAListedNameIsMissingAndNeverBlocks() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        try FileManager.default.createDirectory(
            at: scratch.folder.appendingPathComponent("dir.bin"), withIntermediateDirectories: true)
        #expect(mkfifo(scratch.folder.appendingPathComponent("pipe.bin").path, 0o600) == 0)
        let run = try check("dir.bin 00000000\npipe.bin 00000000\n", format: .sfv, in: scratch)
        #expect(
            run.statuses == ["dir.bin": .unrecoverableMissing, "pipe.bin": .unrecoverableMissing])
    }

    // MARK: - Staying inside the folder

    @Test func refusedNamesAreNeverRead() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let run = try check(
            "../outside.bin 00000000\n/etc/hosts 00000000\n", format: .sfv, in: scratch)
        #expect(run.statuses.values.allSatisfy { $0 == .notInSet })
        #expect(run.docStatus == .checksumMismatch(ChecksumTally(notChecked: 2)))
    }

    @Test func aSymlinkLeadingOutsideTheFolderIsNotFollowed() throws {
        let scratch = try Scratch()
        let outside = try Scratch()
        defer {
            scratch.cleanUp()
            outside.cleanUp()
        }
        let secret = Data("outside".utf8)
        let target = try outside.write("secret.bin", secret)
        try FileManager.default.createSymbolicLink(
            at: scratch.folder.appendingPathComponent("link.bin"), withDestinationURL: target)
        try FileManager.default.createSymbolicLink(
            at: scratch.folder.appendingPathComponent("linkdir"),
            withDestinationURL: outside.folder)
        let text = "link.bin \(Self.crc(secret))\nlinkdir/secret.bin \(Self.crc(secret))\n"
        let run = try check(text, format: .sfv, in: scratch)
        #expect(run.statuses == ["link.bin": .notInSet, "linkdir/secret.bin": .notInSet])
        #expect(run.roster.allSatisfy { $0.sizeBytes == 0 })
    }

    @Test func aSymlinkStayingInsideTheFolderIsFollowed() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let data = Data("inside".utf8)
        let target = try scratch.write("real/data.bin", data)
        try FileManager.default.createSymbolicLink(
            at: scratch.folder.appendingPathComponent("alias.bin"), withDestinationURL: target)
        let run = try check("alias.bin \(Self.crc(data))\n", format: .sfv, in: scratch)
        #expect(run.statuses["alias.bin"] == .ok)
    }

    /// A folder whose name starts with a combining mark is inside the checked folder.
    @Test func aFolderStartingWithACombiningMarkIsInsideTheFolder() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let data = Data("inside".utf8)
        try scratch.write("\u{301}d/data.bin", data)
        let run = try check("\u{301}d/data.bin \(Self.crc(data))\n", format: .sfv, in: scratch)
        #expect(run.statuses["\u{301}d/data.bin"] == .ok)
    }

    // MARK: - Duplicates

    @Test func aFileListedWithTwoChecksumsMatchesOnlyOne() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let data = Data("x".utf8)
        try scratch.write("a.bin", data)
        let run = try check(
            "a.bin \(Self.crc(data))\na.bin 00000000\n", format: .sfv, in: scratch)
        let statuses = run.events.compactMap {
            if case .fileStatusChanged(_, let s) = $0, s != .checking { s } else { nil }
        }
        #expect(statuses.sorted { "\($0)" < "\($1)" } == [.ok, .unrecoverableCorrupt])
        #expect(run.docStatus == .checksumMismatch(ChecksumTally(damaged: 1)))
        // Read once: one file opened and its one byte read, for both lines.
        #expect(run.log.contains("Read 1 file (1 byte)."))
    }

    @Test func onlyAFileTakingMoreThanOneReadShowsChecking() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let small = Data(repeating: 1, count: 64)
        let big = Data(repeating: 2, count: 64 * 3)
        try scratch.write("small.bin", small)
        try scratch.write("big.bin", big)
        let run = try check(
            "small.bin \(Self.crc(small))\nbig.bin \(Self.crc(big))\n", format: .sfv,
            in: scratch, chunkSize: 64)
        let checking = run.events.compactMap {
            if case .fileStatusChanged(let id, .checking) = $0 { id } else { nil }
        }
        #expect(checking == run.roster.filter { $0.name == "big.bin" }.map(\.id))
        #expect(run.statuses == ["small.bin": .ok, "big.bin": .ok])
    }

    // MARK: - Cancel

    @Test func cancelStopsPartWayThroughAFile() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let chunk = 64 << 10
        let big = Data(repeating: 0xAB, count: chunk * 16)
        try scratch.write("big.bin", big)
        try scratch.write("after.bin", Data("after".utf8))
        let text = "big.bin \(Self.crc(big))\nafter.bin \(Self.crc(Data("after".utf8)))\n"
        var progressAfterCancel = 0
        var cancelled = false
        let run = try check(text, format: .sfv, in: scratch, chunkSize: chunk) { event, token in
            guard case .overallProgress(let fraction) = event else { return }
            if cancelled {
                progressAfterCancel += 1
            } else if fraction > 0, fraction < 0.5 {
                cancelled = true
                token.cancel()
            }
        }
        #expect(cancelled)
        #expect(run.finished == .failure(.cancelled))
        #expect(progressAfterCancel == 0, "no further chunk may be read after the cancel")
        // Neither file reached a verdict.
        #expect(run.statuses["big.bin"] == .checking)
        #expect(run.statuses["after.bin"] == nil)
        #expect(run.docStatus == .checking)
    }

    @Test func cancelBeforeHashingEndsCancelled() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let token = ChecksumCancelToken()
        token.cancel()
        let run = try check("a.bin 00000000\n", format: .sfv, in: scratch, token: token)
        #expect(run.finished == .failure(.cancelled))
    }

    // MARK: - Through the stream (bookmarks, unusable files)

    private func collect(_ stream: AsyncStream<EngineEvent>) async -> Run {
        var run = Run()
        for await event in stream { run.events.append(event) }
        return run
    }

    @Test func runResolvesTheAnchorAndChecksItsFolder() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let data = Data("payload".utf8)
        try scratch.write("p.bin", data)
        let anchor = try scratch.write("set.sfv", Data("p.bin \(Self.crc(data))\n".utf8))
        var route = SessionRoute(mode: .verifyRepair)
        route.anchorBookmark = try ScopedAccess.bookmark(for: anchor)
        let run = await collect(ChecksumEngine().run(route))
        #expect(run.statuses == ["p.bin": .ok])
        #expect(run.docStatus == .allFilesOK)
    }

    @Test func aFileReplacedAfterItsLookupIsNotRead() throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let base = try #require(ChecksumFileIO.realPath(scratch.folder.path))
        try scratch.write("a.bin", Data("listed".utf8))
        let lookup = ChecksumFileIO.lookUp("a.bin", inBase: base)
        guard case .file(let path, _, let identity) = lookup else {
            Issue.record("expected a file, got \(lookup)")
            return
        }
        // Another file takes the name between the containment check and the open.
        let other = try scratch.write("other.bin", Data("swapped in".utf8))
        #expect(rename(other.path, path) == 0)

        var buffer = [UInt8](repeating: 0, count: 64)
        let digest = ChecksumFileIO.digest(
            ofFileAt: path, expecting: identity, format: .sfv, buffer: &buffer,
            token: ChecksumCancelToken()
        ) { _ in }
        #expect(digest == .unreadable("it was replaced while being checked"))
    }

    @Test func aSymlinkedChecksumFileChecksTheFolderOfTheFileItPointsTo() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let data = Data("beside the list".utf8)
        let target = try scratch.write("real/set.sfv", Data("p.bin \(Self.crc(data))\n".utf8))
        try scratch.write("real/p.bin", data)
        // A p.bin beside the link that does not match: it must not be the one checked.
        try scratch.write("opened/p.bin", Data("beside the link".utf8))
        let link = scratch.folder.appendingPathComponent("opened/set.sfv")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        #expect(try ChecksumFileParser.load(link).entries.map(\.name) == ["p.bin"])
        var route = SessionRoute(mode: .verifyRepair)
        route.anchorBookmark = try ScopedAccess.bookmark(for: link)
        let run = await collect(ChecksumEngine().run(route))
        #expect(run.statuses == ["p.bin": .ok])
        #expect(run.docStatus == .allFilesOK)
    }

    @Test func anUnusableChecksumFileFailsTheRunWithAReason() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let anchor = try scratch.write("junk.md5", Data("just some text\n".utf8))
        var route = SessionRoute(mode: .verifyRepair)
        route.anchorBookmark = try ScopedAccess.bookmark(for: anchor)
        let run = await collect(ChecksumEngine().run(route))
        #expect(run.docStatus == .notChecksumFile)
        #expect(run.log.contains { $0.contains("junk.md5 is not a checksum file") })
        if case .failure(.launchFailed) = run.finished {
        } else {
            Issue.record("expected launchFailed, got \(String(describing: run.finished))")
        }
    }

    @Test func routerSendsChecksumAnchorsToTheChecksumEngine() async throws {
        let scratch = try Scratch()
        defer { scratch.cleanUp() }
        let anchor = try scratch.write("x.SFV", Data("a 00000000\n".utf8))
        let par2 = try scratch.write("x.par2", Data())
        let router = EngineRouter(
            par2: Marker(name: "par2"), par1: Marker(name: "par1"),
            checksums: Marker(name: "sums"))
        func route(_ url: URL) throws -> SessionRoute {
            var route = SessionRoute(mode: .verifyRepair)
            route.anchorBookmark = try ScopedAccess.bookmark(for: url)
            return route
        }
        #expect(await collect(router.run(try route(anchor))).log == ["sums"])
        #expect(await collect(router.run(try route(par2))).log == ["par2"])
    }

    private struct Marker: PAR2Engine {
        let name: String
        func run(_ route: SessionRoute) -> AsyncStream<EngineEvent> {
            AsyncStream { continuation in
                continuation.yield(.logLine(name))
                continuation.finish()
            }
        }
    }
}
