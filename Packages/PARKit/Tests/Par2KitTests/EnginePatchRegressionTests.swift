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

        init(cancelWhen: (@Sendable (String) -> Bool)? = nil) {
            self.cancelWhen = cancelWhen
        }

        func append(_ line: String) {
            lock.lock()
            storage.append(line)
            if let cancelWhen, cancelWhen(line) { cancelled = true }
            lock.unlock()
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

    /// Runs `par2shim_repair` on its own thread and waits for it. The wait is a hang detector
    /// only (a deadlocked engine never returns): it is far longer than any honest run, even
    /// one queued behind other suites' engine work.
    private func runShim(
        anchor: URL, extraFiles: [URL] = [], repair: Bool, threads: UInt32 = 0,
        controller: Controller
    ) -> Par2ShimResult? {
        final class Box: @unchecked Sendable { var result: Par2ShimResult? }
        let box = Box()
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            let context = Unmanaged.passUnretained(controller).toOpaque()
            let paths = extraFiles.map { strdup($0.path) }
            defer { for path in paths { free(path) } }
            let pointers: [UnsafePointer<CChar>?] = paths.map { UnsafePointer($0) }
            box.result = pointers.withUnsafeBufferPointer { buffer in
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
                        return Unmanaged<Controller>.fromOpaque(context).takeUnretainedValue()
                            .isCancelled ? 1 : 0
                    }, context)
            }
            done.signal()
        }
        thread.start()
        guard done.wait(timeout: .now() + .seconds(600)) == .success else { return nil }
        return box.result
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
        try Par2Create.createSet(
            parFile: parPath, files: files, blockSize: 65536, recoveryBlockCount: 8)

        let controller = Controller(cancelWhen: { $0.hasPrefix("Scanning: ") })
        let result = runShim(anchor: parPath, repair: false, threads: 0, controller: controller)
        let returned = try #require(result, "the cancelled verify never returned")
        #expect(returned == PAR2SHIM_CANCELLED)

        // The engine is usable again afterwards: an uncancelled verify of the same set passes.
        let again = runShim(anchor: parPath, repair: false, controller: Controller())
        #expect(again == PAR2SHIM_SUCCESS)
    }
}
