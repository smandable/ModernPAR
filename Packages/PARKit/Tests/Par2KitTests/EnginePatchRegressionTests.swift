import Foundation
import ModernPARCore
import Par2Cxx
import Testing

@testable import Par2Kit

/// Regression tests for the vendored engine's local patches added with turbo 1.5.0 (each is a
/// "MODERNPAR PATCH" recorded in `Sources/Par2Cxx/vendor/VENDORED.txt`). Each test fails —
/// or hangs, crashes or repairs wrongly — with its patch reverted.
struct EnginePatchRegressionTests {

    // MARK: - Helpers

    /// Thread-safe log sink and cancel switch for the shim's C callbacks (they arrive on
    /// engine worker threads).
    final class Controller: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []
        private var cancelled = false
        private let cancelWhen: (@Sendable (String) -> Bool)?
        private let onLine: (@Sendable (String) -> Void)?

        init(
            cancelWhen: (@Sendable (String) -> Bool)? = nil,
            onLine: (@Sendable (String) -> Void)? = nil
        ) {
            self.cancelWhen = cancelWhen
            self.onLine = onLine
        }

        func append(_ line: String) {
            lock.lock()
            storage.append(line)
            if let cancelWhen, cancelWhen(line) { cancelled = true }
            lock.unlock()
            onLine?(line)
        }
        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
        var lines: [String] {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    /// Runs `par2shim_repair` on its own thread and resumes the caller when it returns. The
    /// wait for it holds no Swift concurrency thread; the test step's watchdog is the hang
    /// detector. Optional, as callers compare it with expected results.
    private func runShim(
        anchor: URL, extraFiles: [URL] = [], repair: Bool, threads: UInt32 = 0,
        controller: Controller
    ) async -> Par2ShimResult? {
        await withCheckedContinuation { (done: CheckedContinuation<Par2ShimResult?, Never>) in
            Thread {
                let context = Unmanaged.passUnretained(controller).toOpaque()
                let paths = extraFiles.map { strdup($0.path) }
                defer { for path in paths { free(path) } }
                let pointers: [UnsafePointer<CChar>?] = paths.map { UnsafePointer($0) }
                let result = pointers.withUnsafeBufferPointer { buffer in
                    par2shim_repair(
                        anchor.path, nil, buffer.baseAddress, buffer.count, threads, 0,
                        repair ? 1 : 0,
                        { context, line, _ in
                            guard let context, let line else { return }
                            Unmanaged<Controller>.fromOpaque(context).takeUnretainedValue()
                                .append(String(cString: line))
                        }, context,
                        { context in
                            guard let context else { return 0 }
                            return Unmanaged<Controller>.fromOpaque(context)
                                .takeUnretainedValue().isCancelled ? 1 : 0
                        }, context)
                }
                done.resume(returning: result)
            }.start()
        }
    }

    private func scratchDirectory(_ tag: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(tag)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Writes `mebibytes` of data that has no repeated 64 KiB block (random bytes, each block
    /// stamped with the file's seed and its own position).
    private func writeDistinctFile(_ url: URL, mebibytes: Int, seed: UInt8) throws {
        var chunk = Data((0..<(1 << 20)).map { _ in UInt8.random(in: .min ... .max) })
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        for index in 0..<mebibytes {
            for block in 0..<16 {
                chunk[block * 65536] = seed
                chunk[block * 65536 + 1] = UInt8(truncatingIfNeeded: index)
                chunk[block * 65536 + 2] = UInt8(truncatingIfNeeded: index >> 8)
                chunk[block * 65536 + 3] = UInt8(block)
            }
            try handle.write(contentsOf: chunk)
        }
    }

    /// A real set over small random files (4 KiB slices), made by the embedded engine.
    private func makeSet(
        in dir: URL, files: [(name: String, size: Int)], recoveryBlocks: UInt32 = 32
    ) async throws -> (par: URL, files: [URL]) {
        var urls: [URL] = []
        for file in files {
            let url = dir.appendingPathComponent(file.name)
            try Data((0..<file.size).map { _ in UInt8.random(in: .min ... .max) }).write(to: url)
            urls.append(url)
        }
        let par = dir.appendingPathComponent("set.par2")
        try await Par2Create.createSet(
            parFile: par, files: urls, blockSize: 4096, recoveryBlockCount: recoveryBlocks)
        return (par, urls)
    }

    /// Rewrites the set's Main packet File ID lists.
    private func rewriteMain(
        in dir: URL, _ change: (_ recoverable: [Data], _ other: [Data]) -> ([Data], [Data])
    ) throws {
        try Par2Surgery.rewrite(folder: dir) { packet in
            guard packet.type == Par2Surgery.mainType else { return [packet] }
            let parts = Par2Surgery.mainParts(packet.body)
            let (recoverable, other) = change(parts.recoverable, parts.other)
            return [
                Par2Surgery.Packet(
                    type: packet.type,
                    body: Par2Surgery.mainBody(
                        sliceSize: parts.sliceSize, recoverable: recoverable, other: other))
            ]
        }
    }

    // MARK: - Cancelling while two files are being scanned

    @Test func cancellingDuringAParallelScanReturnsInsteadOfDeadlocking() async throws {
        // 1.5.0's multi-threaded progress meter took the shared output lock with a bare
        // lock()/unlock() around its flush. Cancellation throws from that flush, so the lock
        // stayed held and the other file thread blocked on its next line forever: the run
        // never returned and kept the engine mutex. Two equal files make both file threads
        // scan at once; the run is cancelled at the first scan progress line.
        let dir = try scratchDirectory("cancel-scan")
        defer { try? FileManager.default.removeItem(at: dir) }
        let files = [dir.appendingPathComponent("a.bin"), dir.appendingPathComponent("b.bin")]
        for (index, file) in files.enumerated() {
            try writeDistinctFile(file, mebibytes: 32, seed: UInt8(index + 1))
        }
        let parPath = dir.appendingPathComponent("set.par2")
        try await Par2Create.createSet(
            parFile: parPath, files: files, blockSize: 65536, recoveryBlockCount: 8)

        let controller = Controller(cancelWhen: { $0.hasPrefix("Scanning: ") })
        let result = await runShim(
            anchor: parPath, repair: false, threads: 0, controller: controller)
        let returned = try #require(result, "the cancelled verify never returned")
        #expect(returned == PAR2SHIM_CANCELLED)

        // The engine is usable again afterwards: an uncancelled verify of the same set passes.
        let again = await runShim(anchor: parPath, repair: false, controller: Controller())
        #expect(again == PAR2SHIM_SUCCESS)
    }

    // MARK: - A Main packet that lists one File ID twice

    @Test(arguments: ["repeated", "listedInBoth"])
    func mainPacketRepeatingAFileIDIsRefused(_ shape: String) async throws {
        // The engine built one source-file object per Main packet ENTRY, so a repeated ID put
        // the same object at two indices: blocks counted twice, two file threads on one file,
        // and a repair that wrote past the end of its block lists. The engine now refuses the
        // set before it scans or touches anything.
        let dir = try scratchDirectory("dup-id")
        defer { try? FileManager.default.removeItem(at: dir) }
        let set = try await makeSet(in: dir, files: [("a.bin", 40_000), ("b.bin", 40_000)])
        try rewriteMain(in: dir) { recoverable, other in
            shape == "repeated"
                ? (recoverable + [recoverable[0]], other) : (recoverable, other + [recoverable[0]])
        }
        let verify = Controller()
        #expect(
            await runShim(anchor: set.par, repair: false, controller: verify)
                == PAR2SHIM_LOGIC_ERROR)
        #expect(verify.lines.contains { $0.contains("more than once") })

        // A repair is refused the same way, and leaves the damaged file as it is.
        var damaged = try Data(contentsOf: set.files[0])
        damaged.replaceSubrange(0..<8192, with: Data(count: 8192))
        try damaged.write(to: set.files[0])
        let repair = Controller()
        #expect(
            await runShim(anchor: set.par, repair: true, controller: repair) == PAR2SHIM_LOGIC_ERROR
        )
        #expect(try Data(contentsOf: set.files[0]) == damaged)
        #expect(!FileManager.default.fileExists(atPath: set.files[0].path + ".1"))
    }

    // MARK: - Two set members that name the same file

    /// A FIFO standing in for a set file: the engine's open of it blocks until `release()`
    /// opens the write end, which holds a file thread inside the window between "is this file
    /// already used?" and claiming it. Released, every blocked reader sees an empty file.
    final class FifoGate: @unchecked Sendable {
        let url: URL
        private let lock = NSLock()
        private var finished = false

        init(_ url: URL) throws {
            self.url = url
            guard mkfifo(url.path, 0o644) == 0 else { throw CocoaError(.fileWriteUnknown) }
        }

        /// Opens and closes the write end once if any reader is waiting; true if one was.
        @discardableResult func release() -> Bool {
            let fd = open(url.path, O_WRONLY | O_NONBLOCK)
            guard fd >= 0 else { return false }
            close(fd)
            return true
        }

        /// Keeps releasing waiting readers from `delay` on until `finish()`. The delay only
        /// decides how long a reader may wait; no outcome a test checks depends on it.
        func releaseContinually(after delay: Duration) {
            Thread.detachNewThread { [self] in
                Thread.sleep(forTimeInterval: Double(delay.components.seconds))
                while !isFinished {
                    release()
                    Thread.sleep(forTimeInterval: 0.01)
                }
            }
        }

        func finish() {
            lock.lock()
            finished = true
            lock.unlock()
        }

        private var isFinished: Bool {
            lock.lock()
            defer { lock.unlock() }
            return finished
        }
    }

    @Test func twoMembersNamingOneFileAreReportedAsADuplicateEveryTime() async throws {
        // Two FileDesc packets with different IDs but the same name make two set members
        // whose target is one file. The duplicate check and the claim on the file were taken
        // under separate holds of one lock, around the file's open, so both file threads could
        // pass the check and verify one file into two members. Here the shared target is a
        // FIFO, so whichever thread opens it first waits there: the other must already see
        // the name as taken. (Unpatched, both wait in the open and no duplicate is reported.)
        let dir = try scratchDirectory("dup-name")
        defer { try? FileManager.default.removeItem(at: dir) }
        let set = try await makeSet(in: dir, files: [("a.bin", 40_000), ("b.bin", 40_000)])
        try Par2Surgery.rewrite(folder: dir) { packet in
            guard packet.type == Par2Surgery.fileDescType,
                Par2Surgery.fileDesc(packet.body).name == "b.bin"
            else { return [packet] }
            var body = packet.body
            body.replaceSubrange(56..<61, with: Data("a.bin".utf8))
            return [Par2Surgery.Packet(type: packet.type, body: body)]
        }
        for file in set.files { try FileManager.default.removeItem(at: file) }
        let gate = try FifoGate(set.files[0])
        defer { gate.finish() }
        let controller = Controller(onLine: { line in
            if line.hasSuffix("a.bin is a duplicate.") { gate.release() }
        })
        // Only for the unpatched engine, which never reports the duplicate.
        gate.releaseContinually(after: .seconds(5))
        #expect(
            await runShim(anchor: set.par, repair: false, threads: 2, controller: controller) != nil
        )
        let duplicates = controller.lines.filter { $0.hasSuffix("a.bin is a duplicate.") }
        #expect(duplicates.count == 1, "\(controller.lines)")
    }

    @Test func anExtraFileListedTwiceIsScannedOnce() async throws {
        // The extra-file scan had the same split check and claim. Both entries name one FIFO;
        // a thread that gets past the check waits in its open until the gate releases it, so
        // unpatched, both entries are scanned and the file is reported twice.
        let dir = try scratchDirectory("dup-extra")
        defer { try? FileManager.default.removeItem(at: dir) }
        let set = try await makeSet(in: dir, files: [("a.bin", 40_000)])
        try FileManager.default.removeItem(at: set.files[0])
        let gate = try FifoGate(dir.appendingPathComponent("extra.bin"))
        defer { gate.finish() }
        gate.releaseContinually(after: .seconds(2))
        let controller = Controller()
        #expect(
            await runShim(
                anchor: set.par, extraFiles: [gate.url, gate.url], repair: false, threads: 2,
                controller: controller) != nil)
        let reports = controller.lines.filter { $0.hasPrefix("File: \"extra.bin\"") }
        #expect(reports.count == 1, "\(controller.lines)")
    }

    // MARK: - ".par2" in a folder name

    @Test func renamedDataIsFoundInAFolderWhoseNameContainsPar2() async throws {
        // The engine decided whether an extra file was a PAR2 file by looking for ".par2"
        // anywhere in its full path, so in a folder such as "show.par2-files" every data file
        // was skipped by the scan and renamed data was never found.
        let parent = try scratchDirectory("par2-in-path")
        defer { try? FileManager.default.removeItem(at: parent) }
        let dir = parent.appendingPathComponent("show.par2-files")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let set = try await makeSet(
            in: dir, files: [("a.bin", 40_000), ("b.bin", 40_000)], recoveryBlocks: 4)
        let renamed = dir.appendingPathComponent("b-renamed.bin")
        try FileManager.default.moveItem(at: set.files[1], to: renamed)

        let controller = Controller()
        let result = await runShim(
            anchor: set.par, extraFiles: [set.files[0], renamed], repair: false,
            controller: controller)
        #expect(result == PAR2SHIM_REPAIR_POSSIBLE)
        #expect(controller.lines.contains { $0.hasSuffix("is a match for \"b.bin\".") })
    }

    // MARK: - A file description with an empty name

    @Test func descriptionWithAnEmptyNameIsIgnoredInsteadOfFailingTheRun() async throws {
        // A name whose first byte is NUL reads as "" in the engine, and the filename
        // translation indexed its first character unchecked: std::out_of_range ended the whole
        // run (and would abort the CLI). The description is now rejected like any malformed
        // packet, and the rest of the set is still verified.
        let dir = try scratchDirectory("empty-name")
        defer { try? FileManager.default.removeItem(at: dir) }
        let set = try await makeSet(in: dir, files: [("a.bin", 40_000), ("b.bin", 40_000)])
        try Par2Surgery.rewrite(folder: dir) { packet in
            guard packet.type == Par2Surgery.fileDescType,
                Par2Surgery.fileDesc(packet.body).name == "b.bin"
            else { return [packet] }
            var body = packet.body
            body[body.startIndex + 56] = 0
            return [Par2Surgery.Packet(type: packet.type, body: body)]
        }
        let controller = Controller()
        let result = await runShim(anchor: set.par, repair: false, controller: controller)
        #expect(result == PAR2SHIM_FILE_IO_ERROR)
        #expect(controller.lines.contains("Target: \"a.bin\" - found."))
        #expect(!controller.lines.contains { $0.hasPrefix("engine exception") })
    }

    // MARK: - A set without slice checksums

    @Test func intactSetWithoutSliceChecksumsVerifiesClean() async throws {
        // With no IFSC packets anywhere the engine can only compare whole-file hashes, but its
        // whole-file branch hashed into a shadowing local and compared the outer, never
        // computed, value: no file ever matched and an intact set read as damaged.
        let dir = try scratchDirectory("no-ifsc")
        defer { try? FileManager.default.removeItem(at: dir) }
        let set = try await makeSet(in: dir, files: [("a.bin", 40_000), ("b.bin", 9_000)])
        try Par2Surgery.rewrite(folder: dir) { $0.type == Par2Surgery.ifscType ? [] : [$0] }
        let controller = Controller()
        #expect(
            await runShim(anchor: set.par, repair: false, controller: controller)
                == PAR2SHIM_SUCCESS)
        #expect(controller.lines.filter { $0.contains(" is a perfect match for ") }.count == 2)
        #expect(controller.lines.contains { $0.hasPrefix("All files are correct") })
    }

    // MARK: - A non-recovery member with no description

    @Test func undescribedNonRecoveryMemberDoesNotFailTheVerify() async throws {
        // The loop that reports members without a description never advanced its file
        // number, so every one was reported as recoverable file 1 and failed the verify,
        // even when it was a non-recovery member that the set does not protect.
        let dir = try scratchDirectory("undescribed-other")
        defer { try? FileManager.default.removeItem(at: dir) }
        let set = try await makeSet(in: dir, files: [("a.bin", 40_000), ("b.bin", 9_000)])
        let unknownID = Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
        try rewriteMain(in: dir) { recoverable, other in (recoverable, other + [unknownID]) }
        let controller = Controller()
        #expect(
            await runShim(anchor: set.par, repair: false, controller: controller)
                == PAR2SHIM_SUCCESS)
        #expect(
            controller.lines.contains("No details available for non-recoverable file number 1"))
        #expect(!controller.lines.contains { $0.contains("for recoverable file number") })
    }

    // MARK: - Non-recovery members whose data matches a recoverable one

    /// Adds `content` to the set in `dir` as a NON-recovery member called `name`: its FileDesc
    /// and IFSC packets come from a one-file set made beside it, its ID goes in the Main
    /// packet's non-recovery list, and the file itself is written into `dir`.
    private func addNonRecoveryMember(_ name: String, content: Data, to dir: URL) async throws {
        let side = try scratchDirectory("other-member")
        defer { try? FileManager.default.removeItem(at: side) }
        let file = side.appendingPathComponent(name)
        try content.write(to: file)
        let sidePar = side.appendingPathComponent("side.par2")
        try await Par2Create.createSet(
            parFile: sidePar, files: [file], blockSize: 4096, recoveryBlockCount: 1)
        let sidePackets = try Par2Surgery.read(sidePar)
        let desc = try #require(sidePackets.first { $0.type == Par2Surgery.fileDescType })
        let ifsc = try #require(sidePackets.first { $0.type == Par2Surgery.ifscType })
        let id = Par2Surgery.fileDesc(desc.body).id
        try Par2Surgery.rewrite(folder: dir) { packet in
            guard packet.type == Par2Surgery.mainType else { return [packet] }
            let parts = Par2Surgery.mainParts(packet.body)
            let main = Par2Surgery.Packet(
                type: packet.type,
                body: Par2Surgery.mainBody(
                    sliceSize: parts.sliceSize, recoverable: parts.recoverable,
                    other: parts.other + [id]))
            return [main, desc, ifsc]
        }
        try content.write(to: dir.appendingPathComponent(name))
    }

    @Test func repairNeverMovesANonRecoveryFileOntoARecoverableName() async throws {
        // n.bin is a non-recovery member holding exactly a.bin's data, and a.bin is missing.
        // The scan of n.bin full-matched a.bin, gave a.bin n.bin's file as its complete copy,
        // and the repair then RENAMED n.bin to a.bin: the non-recovery file vanished. Its
        // blocks now count as a partial match, so the repair copies them and n.bin stays.
        let dir = try scratchDirectory("other-full-match")
        defer { try? FileManager.default.removeItem(at: dir) }
        let set = try await makeSet(in: dir, files: [("a.bin", 40_000), ("b.bin", 40_000)])
        let original = try Data(contentsOf: set.files[0])
        try await addNonRecoveryMember("n.bin", content: original, to: dir)
        try FileManager.default.removeItem(at: set.files[0])
        let other = dir.appendingPathComponent("n.bin")

        let controller = Controller()
        let result = await runShim(anchor: set.par, repair: true, controller: controller)
        #expect(result == PAR2SHIM_SUCCESS)
        #expect(try Data(contentsOf: set.files[0]) == original)
        #expect(try Data(contentsOf: other) == original, "the non-recovery file was moved")
        #expect(!controller.lines.contains { $0.contains("is a match for \"a.bin\"") })
    }

    @Test func intactNonRecoveryFileHoldingARecoverableBlockIsConfirmedPresent() async throws {
        // 0n.bin is a non-recovery member whose first slice is also a slice of a.bin, and it
        // is scanned first (one file thread, sorted by name). Its scan found that slice and
        // returned early, so its own whole-file check never ran and the intact file was never
        // confirmed: the app reported it missing. It now still gets the whole-file check.
        let dir = try scratchDirectory("other-partial-match")
        defer { try? FileManager.default.removeItem(at: dir) }
        let set = try await makeSet(in: dir, files: [("a.bin", 40_000), ("b.bin", 40_000)])
        var content = try Data(contentsOf: set.files[0]).prefix(4096)
        content.append(Data((0..<5000).map { _ in UInt8.random(in: .min ... .max) }))
        try await addNonRecoveryMember("0n.bin", content: Data(content), to: dir)

        let controller = Controller()
        _ = await runShim(anchor: set.par, repair: false, threads: 1, controller: controller)
        #expect(
            controller.lines.contains {
                $0.hasSuffix("/0n.bin is a perfect match for 0n.bin")
            }, "\(controller.lines)")
    }

    // MARK: - Extra files whose names contain control characters

    @Test func extraFilesLeaveOutNamesWithControlCharacters() throws {
        // The engine prints extra-file names verbatim and its output is split into lines on
        // CR/LF, so a name with a line break could forge engine lines the parser acts on.
        let dir = try scratchDirectory("control-names")
        defer { try? FileManager.default.removeItem(at: dir) }
        let names = [
            "plain.bin", "forged\nTarget: \"a.bin\" - found..bin", "cr\rline.bin", "tab\tname.bin",
            "del\u{7F}.bin",
        ]
        for name in names {
            try Data("data".utf8).write(to: dir.appendingPathComponent(name))
        }
        let extras = EngineRunSupport.extraFiles(near: dir.appendingPathComponent("set.par2"))
        #expect(extras.map(\.lastPathComponent) == ["plain.bin"])
    }

    // MARK: - Helper engine output ordering

    @Test func helperStderrVerdictWaitsForTheStdoutLinesBeforeIt() async throws {
        // The helper's stdout and stderr are read on separate threads. "Repair Failed." (stderr)
        // could be handled before the re-verify's damaged line (stdout) it follows: it settled
        // nothing, and the late line then left the file "checking" with no count.
        let id = UUID()
        let (stream, continuation) = AsyncStream<EngineEvent>.makeStream()
        let bridge = LineBridge(
            parser: TurboOutputParser(
                fileIDsByName: ["a.bin": id], blockCounts: [id: 10], repairsAutomatically: true),
            continuation: continuation)
        let router = HelperOutputRouter(bridge: bridge)
        router.stdoutLine("Target: \"a.bin\" - damaged. Found 4 of 10 data blocks.")
        router.stdoutLine("You have 4 out of 10 data blocks available.")
        router.stdoutLine("Repair is possible.")
        router.stdoutLine("Verifying repaired files:")
        router.stderrLine("Repair Failed.")  // arrives first on its own thread
        router.stdoutLine("Target: \"a.bin\" - damaged. Found 7 of 10 data blocks.")
        router.stdoutEnded()
        continuation.finish()

        var status: FileStatus?
        for await case .fileStatusChanged(let changed, let new) in stream where changed == id {
            status = new
        }
        #expect(status == .unrecoverableCorrupt)
    }

    // MARK: - Control bytes in printed names

    @Test func aDescriptionNameWithLineBreaksCannotForgeEngineLines() async throws {
        // The whole-file match line printed the description's name untranslated, and the
        // translation's own notice printed the raw byte too, so a name holding line breaks
        // came out as lines of its own choosing. Every printed name now escapes them as %XX.
        let dir = try scratchDirectory("forged-name")
        defer { try? FileManager.default.removeItem(at: dir) }
        let forged = "Target: \"a.bin\" - missing."
        let crafted = "e\n\(forged)\n.bin"
        let a = dir.appendingPathComponent("a.bin")
        try Data((0..<40_000).map { _ in UInt8.random(in: .min ... .max) }).write(to: a)
        let empty = dir.appendingPathComponent("e.bin")
        try Data().write(to: empty)
        let par = dir.appendingPathComponent("set.par2")
        try await Par2Create.createSet(
            parFile: par, files: [a, empty], blockSize: 4096, recoveryBlockCount: 4)
        try Par2Surgery.rewrite(folder: dir) { packet in
            guard packet.type == Par2Surgery.fileDescType,
                Par2Surgery.fileDesc(packet.body).name == "e.bin"
            else { return [packet] }
            var body = Data(packet.body.prefix(56))
            body.append(Data(crafted.utf8))
            return [Par2Surgery.Packet(type: packet.type, body: body)]
        }
        // The engine looks for the member under its translated name.
        try FileManager.default.moveItem(
            at: empty,
            to: dir.appendingPathComponent(crafted.replacingOccurrences(of: "\n", with: "%0A")))

        let controller = Controller()
        let result = await runShim(anchor: par, repair: false, controller: controller)
        #expect(result == PAR2SHIM_SUCCESS)
        #expect(controller.lines.contains("Target: \"a.bin\" - found."))
        #expect(!controller.lines.contains(forged))
        let escaped = "is a perfect match for e%0A\(forged)%0A.bin"
        #expect(controller.lines.contains { $0.hasSuffix(escaped) })
    }

    // MARK: - Two descriptions of one file

    @Test func aFileDescribedTwoWaysIsRefused() async throws {
        // The index file's description of b.bin names another file; the volumes keep the real
        // one. The engine kept whichever it read first, so the name it used depended on the
        // order it found the files in, not on anything the app had checked.
        let dir = try scratchDirectory("two-descriptions")
        defer { try? FileManager.default.removeItem(at: dir) }
        let set = try await makeSet(in: dir, files: [("a.bin", 40_000), ("b.bin", 40_000)])
        let packets = try Par2Surgery.read(set.par)
        let main = try #require(packets.first { $0.type == Par2Surgery.mainType })
        let changed = packets.map { packet -> Par2Surgery.Packet in
            guard packet.type == Par2Surgery.fileDescType,
                Par2Surgery.fileDesc(packet.body).name == "b.bin"
            else { return packet }
            var body = Data(packet.body.prefix(56))
            body.append(Data("c.bin".utf8))
            return Par2Surgery.Packet(type: packet.type, body: body)
        }
        try Par2Surgery.encode(changed, setID: MD5Digest.hash(main.body).bytes).write(to: set.par)

        let controller = Controller()
        let result = await runShim(anchor: set.par, repair: true, controller: controller)
        #expect(result == PAR2SHIM_LOGIC_ERROR)
        #expect(controller.lines.contains { $0.contains("in two different ways") })
        #expect(!controller.lines.contains { $0.hasPrefix("Target: ") })
    }
}
