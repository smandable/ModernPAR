import Foundation
import Testing
import zlib

@testable import ModernPARCore

/// A checksum file opened in a set window: the session parses it, auto-checks through the
/// same event stream as a PAR verify, words the list for checksums, and arms post-processing
/// only when every file matched. Waits re-check the session a bounded number of times;
/// nothing here asserts on a clock.
@MainActor
struct ChecksumSessionTests {

    /// Waits until `condition` holds, re-checking it every 10 ms. The bound is a number of
    /// checks, not a time budget the test asserts on: it only turns a run that never ends
    /// into a recorded issue instead of a hung test run.
    private func until(
        checks: Int = 6_000, sourceLocation: SourceLocation = #_sourceLocation,
        _ condition: () -> Bool
    ) async {
        for _ in 0..<checks {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        if !condition() {
            Issue.record("the awaited condition never held", sourceLocation: sourceLocation)
        }
    }

    private func scratch() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("sum-session-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func crc(_ text: String) -> String {
        let data = Data(text.utf8)
        let value = data.withUnsafeBytes { raw in
            crc32(0, raw.bindMemory(to: Bytef.self).baseAddress, uInt(raw.count))
        }
        return String(format: "%08x", UInt32(value))
    }

    /// One good, one damaged, one missing file beside `name`.
    private func mixedSet(in folder: URL, named name: String = "set.sfv") throws -> URL {
        try Data("good".utf8).write(to: folder.appendingPathComponent("good.bin"))
        try Data("damaged".utf8).write(to: folder.appendingPathComponent("bad.bin"))
        let sfv = folder.appendingPathComponent(name)
        try Data(
            "good.bin \(crc("good"))\nbad.bin \(crc("original"))\nmissing.bin \(crc("x"))\n".utf8
        ).write(to: sfv)
        return sfv
    }

    private func openAndCheck(_ url: URL, engine: any PAR2Engine = ChecksumEngine())
        async -> OperationSession
    {
        let session = OperationSession()
        let before = session.runEnded
        session.open(url, thenVerifyUsing: engine, autoRepair: true)
        // Parse, then the check: the run end that follows the parse.
        await until { session.lastRunEnd != nil && !session.isBusy }
        #expect(session.runEnded > before)
        return session
    }

    @Test func openingAnSFVChecksItsFiles() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let sfv = try mixedSet(in: folder)
        let session = await openAndCheck(sfv)

        #expect(session.checksumFormat == .sfv)
        #expect(session.checksumList?.entries.count == 3)
        #expect(session.parSet == nil, "a checksum file is not a PAR set")
        #expect(session.anchorURL?.resolvingSymlinksInPath() == sfv.resolvingSymlinksInPath())
        #expect(session.fileListKind == .checksumList)
        #expect(session.rosterBytes == 11, "good.bin and bad.bin, summed once for the header")
        let byName = Dictionary(uniqueKeysWithValues: session.rows.map { ($0.name, $0.status) })
        #expect(
            byName == [
                "good.bin": .ok, "bad.bin": .unrecoverableCorrupt,
                "missing.bin": .unrecoverableMissing,
            ])
        #expect(session.docStatus == .checksumMismatch(ChecksumTally(damaged: 1, missing: 1)))
        #expect(session.docStatus.isFailureEndState)
        #expect(session.rows.allSatisfy { $0.blocksNeeded == 0 })
        #expect(session.lastRunEnd?.kind == .verifyRepair)
        #expect(session.lastRunEnd?.triggersPostProcess == false)
        #expect(session.postProcessReady == 0, "a failed check must not post-process")
        #expect(!session.parFilesAreDone)
    }

    @Test func anAllCorrectCheckArmsPostProcessing() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("rar".utf8).write(to: folder.appendingPathComponent("movie.rar"))
        let md5 = folder.appendingPathComponent("movie.md5")
        try Data("\(MD5Digest.hash(Data("rar".utf8)).uuidHex)  movie.rar\n".utf8).write(to: md5)
        let session = await openAndCheck(md5)

        #expect(session.docStatus == .allFilesOK)
        #expect(session.rows.map(\.status) == [.ok])
        #expect(session.lastRunEnd?.triggersPostProcess == true)
        #expect(session.postProcessReady == 1)
        // The checksum file is not a par file: the sweep never takes it.
        session.trashesParFilesWhenDone = true
        #expect(!session.parFilesAreDone)
        #expect(FileManager.default.fileExists(atPath: md5.path))
    }

    @Test func verifyRunsTheCheckAgain() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let sfv = try mixedSet(in: folder)
        let session = await openAndCheck(sfv)
        #expect(session.postProcessReady == 0)
        // Fix the damage and the missing file, then Verify.
        try Data("original".utf8).write(to: folder.appendingPathComponent("bad.bin"))
        try Data("x".utf8).write(to: folder.appendingPathComponent("missing.bin"))
        let ended = session.runEnded
        session.requestVerify(using: ChecksumEngine(), autoRepair: true)
        await until { session.runEnded > ended && !session.isBusy }
        #expect(session.docStatus == .allFilesOK)
        #expect(session.postProcessReady == 1)
        #expect(session.checksumFormat == .sfv, "a re-run keeps the document")
    }

    @Test func anUnusableChecksumFileOpensWithAReasonAndRunsNothing() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let sfv = folder.appendingPathComponent("notes.sfv")
        try Data("These are my notes.\n".utf8).write(to: sfv)
        let session = OperationSession()
        let before = session.runEnded
        session.open(sfv, thenVerifyUsing: ChecksumEngine(), autoRepair: true)
        await until { session.runEnded > before }
        #expect(session.docStatus == .notChecksumFile)
        #expect(session.checksumFormat == .sfv)
        #expect(session.checksumList == nil)
        #expect(session.lastRunEnd == nil, "nothing ran")
        #expect(session.log.contains { $0.contains("is not a checksum file") })
        #expect(session.fileListKind == .checksumList)
    }

    /// A checksum file that turns unusable between opening and Verify keeps its own status:
    /// the engine's launch failure must not overwrite it with the PAR wording.
    @Test func aChecksumFileSpoiledBeforeVerifyStaysNotAChecksumFile() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("good".utf8).write(to: folder.appendingPathComponent("good.bin"))
        let sfv = folder.appendingPathComponent("set.sfv")
        try Data("good.bin \(crc("good"))\n".utf8).write(to: sfv)
        let session = await openAndCheck(sfv)
        #expect(session.docStatus == .allFilesOK)

        try Data("now just a note\n".utf8).write(to: sfv)
        let ended = session.runEnded
        session.requestVerify(using: ChecksumEngine(), autoRepair: false)
        await until { session.runEnded > ended && !session.isBusy }
        #expect(session.docStatus == .notChecksumFile)
        #expect(session.docStatus.isFailureEndState)
        #expect(session.lastRunEnd?.status == .notChecksumFile)
        #expect(session.log.contains { $0.contains("set.sfv is not a checksum file") })
        #expect(session.postProcessReady == 1, "only the first, clean check armed it")
    }

    /// Opened through a symlink, the window stands for the file the link points to (opening
    /// goes through a bookmark, which resolves the link): its folder is the one checked and
    /// the one a grant would be asked for.
    @Test func aSymlinkedChecksumFileOpensAsTheFileItPointsTo() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let real = folder.appendingPathComponent("real", isDirectory: true)
        let opened = folder.appendingPathComponent("opened", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: opened, withIntermediateDirectories: true)
        let target = try mixedSet(in: real)
        // Files beside the link that would all match: they must not be the ones checked.
        for name in ["good.bin", "bad.bin", "missing.bin"] {
            try Data("x".utf8).write(to: opened.appendingPathComponent(name))
        }
        try Data("good.bin \(crc("x"))\nbad.bin \(crc("x"))\nmissing.bin \(crc("x"))\n".utf8)
            .write(to: opened.appendingPathComponent("other.sfv"))
        let link = opened.appendingPathComponent("set.sfv")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let session = await openAndCheck(link)
        // Not `resolvingSymlinksInPath()` on the anchor: that would hide which folder it names.
        #expect(
            session.anchorURL?.deletingLastPathComponent().resolvingSymlinksInPath()
                == real.resolvingSymlinksInPath())
        #expect(session.docStatus == .checksumMismatch(ChecksumTally(damaged: 1, missing: 1)))
        #expect(session.checksumOpenedLink == link.path)
    }

    /// The window says when the list it shows was opened through a link. A Finder open's
    /// security-scoped bookmark resolves the link, so the route carries the opened path;
    /// the window passes it on for a fresh open only.
    @Test func aChecksumFileOpenedThroughALinkSaysWhichFolderIsChecked() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let sub = folder.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let target = try mixedSet(in: sub, named: "master.sfv")
        let link = folder.appendingPathComponent("set.sfv")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let model = AppModel(par2Engine: ChecksumEngine())
        let route = model.makeRoute(opening: link)
        #expect(route.openedLinkPath == link.path)
        #expect(model.makeRoute(opening: target).openedLinkPath == nil, "not a link")

        // What the window does with a fresh route: resolve the bookmark, open what it gives.
        let resolved = try ScopedAccess.resolve(try #require(route.anchorBookmark))
        defer { if resolved.didStart { resolved.url.stopAccessingSecurityScopedResource() } }
        #expect(
            resolved.url.resolvingSymlinksInPath() == target.resolvingSymlinksInPath(),
            "the bookmark has already resolved the link")
        let session = OperationSession()
        session.open(
            resolved.url, thenVerifyUsing: ChecksumEngine(),
            openedThroughLink: route.openedLinkPath)
        await until { session.lastRunEnd != nil && !session.isBusy }
        #expect(session.checksumOpenedLink == link.path)
        let lines = session.log.filter { $0.contains("is a link to") }
        #expect(lines.count == 1)
        #expect(
            lines.first?.hasSuffix(
                "sub/master.sfv: the files beside that file are the ones checked.") == true)
        #expect(lines.first?.hasPrefix("“set.sfv” is a link to ") == true)

        // A restored window opens the resolved file with no link to pass on.
        let restored = OperationSession()
        restored.open(resolved.url)
        await until { restored.checksumList != nil && !restored.isBusy }
        #expect(restored.checksumOpenedLink == nil)
        #expect(!restored.log.contains { $0.contains("is a link to") })
    }

    /// Cancel through the window, against the real engine: the run is held after its first
    /// chunk of a 64-chunk file, cancelled, then let go. Not one more chunk may be read.
    @Test func cancellingTheCheckStopsTheEnginePartWayThroughAFile() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let chunk = 4 << 10
        let big = Data(repeating: 0xAB, count: chunk * 64)
        try big.write(to: folder.appendingPathComponent("big.bin"))
        let value = big.withUnsafeBytes { raw in
            crc32(0, raw.bindMemory(to: Bytef.self).baseAddress, uInt(raw.count))
        }
        let sfv = folder.appendingPathComponent("set.sfv")
        try Data("big.bin \(String(format: "%08x", UInt32(value)))\n".utf8).write(to: sfv)

        let gate = ChunkGate()
        let engine = ChecksumEngine(chunkSize: chunk, chunkHook: gate.pass)
        let session = OperationSession()
        session.open(sfv, thenVerifyUsing: engine, autoRepair: true)
        guard await gate.waitUntilHeld() else {
            Issue.record("the engine never read a chunk")
            gate.release()
            return
        }
        #expect(session.isBusy)
        session.cancel()
        // The session's cancel must reach the engine's own flag, by ending its stream.
        await until { gate.token?.isCancelled == true }
        gate.release()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            ChecksumEngine.queue.async { done.resume() }  // the held run has returned
        }

        #expect(gate.chunks == 1, "no chunk may be read after the cancel")
        #expect(session.docStatus == .cancelled)
        #expect(session.lastRunEnd?.wasCancelled == true)
        #expect(session.postProcessReady == 0)
        #expect(session.rows.first?.status != .ok)
    }

    /// Holds the engine queue inside its first chunk until released.
    private final class ChunkGate: @unchecked Sendable {
        private let lock = NSLock()
        private let held = DispatchSemaphore(value: 0)
        private let released = DispatchSemaphore(value: 0)
        private var count = 0
        private var seenToken: ChecksumCancelToken?

        var chunks: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }
        var token: ChecksumCancelToken? {
            lock.lock()
            defer { lock.unlock() }
            return seenToken
        }

        func pass(_ token: ChecksumCancelToken) {
            lock.lock()
            count += 1
            seenToken = token
            let first = count == 1
            lock.unlock()
            if first {
                held.signal()
                released.wait()
            }
        }

        func release() { released.signal() }

        /// Bounded like `until`: false rather than a hang when the engine never gets there.
        func waitUntilHeld() async -> Bool {
            await withCheckedContinuation { (reached: CheckedContinuation<Bool, Never>) in
                DispatchQueue.global().async {
                    reached.resume(returning: self.held.wait(timeout: .now() + 60) == .success)
                }
            }
        }
    }

    // MARK: - Opening a folder

    @Test func aFolderWithoutAPARSetAnchorsOnItsChecksumFile() throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data().write(to: folder.appendingPathComponent("b.md5"))
        try Data().write(to: folder.appendingPathComponent("a.sfv"))
        // A folder named like a checksum file is not one.
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("0.sfv"), withIntermediateDirectories: true)
        #expect(OperationSession.anchorFile(for: folder)?.lastPathComponent == "a.sfv")
        try FileManager.default.removeItem(at: folder.appendingPathComponent("a.sfv"))
        #expect(OperationSession.anchorFile(for: folder)?.lastPathComponent == "b.md5")
    }

    @Test func aPARSetInTheFolderWinsOverAChecksumFile() throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data().write(to: folder.appendingPathComponent("a.sfv"))
        try Data().write(to: folder.appendingPathComponent("z.par2"))
        #expect(OperationSession.anchorFile(for: folder)?.lastPathComponent == "z.par2")
    }

    // MARK: - Wording and order

    @Test func theListHasItsOwnWords() {
        let kind = FileListKind.checksumList
        #expect(kind.listLabel == "Files in the checksum file")
        #expect(FileStatus.ok.statusText(in: kind) == "OK")
        #expect(FileStatus.unrecoverableCorrupt.statusText(in: kind) == "Bad checksum")
        #expect(FileStatus.unrecoverableMissing.statusText(in: kind) == "Missing")
        #expect(FileStatus.possibleError.statusText(in: kind) == "Could not be read")
        #expect(FileStatus.notInSet.statusText(in: kind).hasPrefix("Not checked"))
        #expect(FileStatus.pending.statusText(in: kind) == "Not checked yet")
        // No PAR words: nothing here is recoverable.
        for status in [FileStatus.ok, .unrecoverableCorrupt, .unrecoverableMissing, .possibleError]
        {
            #expect(!status.statusText(in: kind).contains("recover"), "\(status)")
        }
    }

    @Test func statusSortPutsProblemsFirst() {
        let rows = [
            FileEntry(name: "a", status: .ok), FileEntry(name: "b", status: .pending),
            FileEntry(name: "c", status: .possibleError),
            FileEntry(name: "d", status: .unrecoverableMissing),
            FileEntry(name: "e", status: .notInSet),
            FileEntry(name: "f", status: .unrecoverableCorrupt),
        ]
        let sorted = rows.sorted(using: FileEntryComparator(.status, kind: .checksumList))
        #expect(sorted.map(\.name) == ["d", "f", "c", "e", "a", "b"])
    }

    @Test func statusLineCountsAndNotices() {
        let tally = ChecksumTally(damaged: 2, missing: 1)
        #expect(tally.summary == "2 damaged, 1 missing")
        #expect(
            ChecksumTally(unreadable: 1, notChecked: 3).summary == "1 unreadable, 3 not checked")
        #expect(ChecksumTally().isClean)
        let context = CompletionNoticeContext(
            documentName: "set.sfv", revealURL: nil, unattended: false)
        let notice = CompletionNotices.verifyNotice(
            status: .checksumMismatch(tally), context: context)
        #expect(notice?.outcome == .damaged)
        #expect(notice?.title == "Files do not match")
        #expect(notice?.body == "“set.sfv”: 2 damaged, 1 missing.")
        #expect(
            CompletionNotices.verifyNotice(status: .notChecksumFile, context: context)?.outcome
                == .failed)
        // Nothing damaged or missing: the notice says the check was incomplete instead.
        let incomplete = CompletionNotices.verifyNotice(
            status: .checksumMismatch(ChecksumTally(unreadable: 1, notChecked: 2)),
            context: context)
        #expect(incomplete?.outcome == .checkIncomplete)
        #expect(incomplete?.title == "Not every file was checked")
        #expect(incomplete?.body == "“set.sfv”: 1 unreadable, 2 not checked.")
        #expect(
            CompletionNotices.verifyNotice(
                status: .checksumMismatch(ChecksumTally(missing: 1, notChecked: 2)),
                context: context)?.title == "Files do not match")
        // Unattended mode posts its own failure notification.
        let unattended = CompletionNoticeContext(
            documentName: "set.sfv", revealURL: nil, unattended: true)
        #expect(
            CompletionNotices.verifyNotice(status: .checksumMismatch(tally), context: unattended)
                == nil)
        #expect(DocStatus.notChecksumFile.isFailureEndState)
        #expect(!DocStatus.checksumMismatch(tally).isGreenEndState)
    }

    @Test func finderServiceTakesChecksumFiles() {
        let urls = [
            URL(fileURLWithPath: "/x/a.sfv"), URL(fileURLWithPath: "/x/b.MD5"),
            URL(fileURLWithPath: "/x/notes.txt"),
        ]
        let result = FinderServiceRouting.verifyTargets(from: urls, isDirectory: { _ in false })
        #expect(result == .success(Array(urls.prefix(2))))
    }
}

extension MD5Digest {
    /// Lower-case hex, as md5 files write it.
    fileprivate var uuidHex: String { bytes.map { String(format: "%02x", $0) }.joined() }
}
