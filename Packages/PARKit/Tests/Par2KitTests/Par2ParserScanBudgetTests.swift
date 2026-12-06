import Foundation
import Par2Cxx
import Testing

@testable import ModernPARCore
@testable import Par2Kit

/// Scanning a .par2 file for packets costs time in proportion to its size, in the app's parser
/// and in the engine's loader (vendor patch 21), and both stop at the same point.
struct Par2ParserScanBudgetTests {

    private func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("scan-budget-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func le64(_ value: Int) -> Data {
        withUnsafeBytes(of: UInt64(value).littleEndian) { Data($0) }
    }

    /// A real set over one file, in `dir`; returns its index file.
    private func makeSet(in dir: URL) throws -> URL {
        let file = dir.appendingPathComponent("a.bin")
        try Data((0..<40_000).map { _ in UInt8.random(in: .min ... .max) }).write(to: file)
        let par = dir.appendingPathComponent("set.par2")
        try Par2Create.createSet(
            parFile: par, files: [file], blockSize: 4096, recoveryBlockCount: 4)
        return par
    }

    /// `prefix` bytes of packet headers, one every 16 bytes, each claiming the rest of the file
    /// (so each fails its checksum only after hashing all of it), in front of `index`.
    private func crafted(prefix: Int, index: Data) -> Data {
        let total = prefix + index.count
        var data = Data(capacity: total)
        var offset = 0
        while offset < prefix {
            data.append(Par2Parser.packetMagic)
            data.append(le64(total - offset))
            offset += 16
        }
        data.append(index)
        return data
    }

    @Test func aFileOfFailingPacketHeadersCostsAFewTimesItsSize() {
        let size = 256 * 1024
        let data = crafted(prefix: size, index: Data())
        let scan = Par2Parser.scan(data)
        // Hashing every candidate in full would be about size² / 32 bytes (2 GiB here).
        #expect(scan.failedHashBytes <= 3 * data.count + (1 << 20))
        #expect(scan.stoppedAtBudget)
        #expect(scan.packets.isEmpty)
    }

    @Test func aDamagedRealFileStillYieldsEveryOtherPacket() throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let index = try Data(contentsOf: try makeSet(in: dir))
        let intact = Par2Parser.scan(index)
        #expect(intact.packets.count > 3)

        // The first two packets' lengths each claim the rest of the file: both fail after
        // hashing all of it, and the scan goes on to every packet after them.
        var damaged = index
        let second = Int(index.leUInt64(at: 8)!)
        damaged.replaceSubrange(8..<16, with: le64(index.count))
        damaged.replaceSubrange((second + 8)..<(second + 16), with: le64(index.count - second))
        let scan = Par2Parser.scan(damaged)
        #expect(!scan.stoppedAtBudget)
        #expect(scan.packets.count == intact.packets.count - 2)
    }

    @Test func aCancelledOpenStopsReadingTheSet() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let par = try makeSet(in: dir)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return Result { try Par2Parser.loadSet(anchor: par) }
        }
        let result = await task.value
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(Par2Parser.scan(try Data(contentsOf: par), isCancelled: { true }).cancelled)
    }

    @Test func theEngineStopsScanningWhereTheAppDoes() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let par = try makeSet(in: dir)
        let data = crafted(prefix: 64 * 1024, index: try Data(contentsOf: par))
        try data.write(to: par)

        // The app's parser gives up inside the headers and never reaches the real packets.
        let scan = Par2Parser.scan(data)
        #expect(scan.stoppedAtBudget)
        #expect(scan.packets.isEmpty)

        // So does the engine (it still reads the set's other files).
        let lines = await verify(anchor: par)
        guard let loading = lines.firstIndex(of: "Loading \"set.par2\".") else {
            Issue.record("no loading line: \(lines)")
            return
        }
        let verdict = lines[(loading + 1)...].first {
            $0.hasPrefix("Loaded ") || $0 == "No new packets found"
        }
        #expect(verdict == "No new packets found")
    }

    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []
        func append(_ line: String) {
            lock.lock()
            storage.append(line)
            lock.unlock()
        }
        var all: [String] {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    private func verify(anchor: URL) async -> [String] {
        let lines = Lines()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            Thread {
                let context = Unmanaged.passUnretained(lines).toOpaque()
                _ = par2shim_repair_vetted(
                    anchor.path, nil, nil, 0, 0, 0, 0,
                    { context, line, _ in
                        guard let context, let line else { return }
                        Unmanaged<Lines>.fromOpaque(context).takeUnretainedValue()
                            .append(String(cString: line))
                    }, context, nil, nil, nil, nil)
                done.resume()
            }.start()
        }
        return lines.all
    }
}
