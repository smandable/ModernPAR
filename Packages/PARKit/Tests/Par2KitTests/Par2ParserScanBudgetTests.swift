import Foundation
import Par2Cxx
import Testing

@testable import ModernPARCore
@testable import Par2Kit

/// Scanning a .par2 file for packets costs time in proportion to its size, in the app's parser
/// and in the engine's loader (vendor patch 21), and both stop at the same point: one honest
/// damage does not reach, and both say so when they stop. The engine's scan heeds Cancel.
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
    private func makeSet(in dir: URL) async throws -> URL {
        let file = dir.appendingPathComponent("a.bin")
        try Data((0..<40_000).map { _ in UInt8.random(in: .min ... .max) }).write(to: file)
        let par = dir.appendingPathComponent("set.par2")
        try await Par2Create.createSet(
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
        // Hashing every candidate in full would be about size² / 32 bytes (2 GiB here); the
        // budget, plus the one candidate that crosses it, is far less.
        #expect(scan.failedHashBytes <= 9 * data.count + (64 << 20))
        #expect(scan.stoppedAtBudget)
        #expect(scan.packets.isEmpty)
    }

    /// A real set whose largest volume is over a MiB; returns that volume.
    private func makeLargeVolume(in dir: URL) async throws -> URL {
        let file = dir.appendingPathComponent("a.bin")
        try Data((0..<(4 << 20)).map { _ in UInt8.random(in: .min ... .max) }).write(to: file)
        try await Par2Create.createSet(
            parFile: dir.appendingPathComponent("set.par2"), files: [file],
            blockSize: 256 * 1024, recoveryBlockCount: 8)
        let volumes = try FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey]
        ).filter { $0.lastPathComponent.hasPrefix("set.vol") }
        let largest = try #require(
            volumes.max {
                (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) ?? 0
                    < (try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) ?? 0
            })
        #expect(try Data(contentsOf: largest).count > (1 << 20))
        return largest
    }

    @Test func aDamagedRealFileStillYieldsEveryOtherPacket() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let volume = try await makeLargeVolume(in: dir)
        let intactData = try Data(contentsOf: volume)
        let intact = Par2Parser.scan(intactData)
        #expect(intact.packets.count > 8)

        // The first six packets' lengths each claim the rest of the file: each fails after
        // hashing nearly all of it, six times the file in all, and the scan goes on to every
        // packet after them.
        var damaged = intactData
        var offset = 0
        for _ in 0..<6 {
            let length = Int(intactData.leUInt64(at: offset + 8)!)
            damaged.replaceSubrange(
                (offset + 8)..<(offset + 16), with: le64(damaged.count - offset))
            offset += length
        }
        try damaged.write(to: volume)
        let scan = Par2Parser.scan(damaged)
        #expect(!scan.stoppedAtBudget)
        #expect(scan.packets.count == intact.packets.count - 6)
        let recovery = Set(
            scan.packets.filter { $0.type == Par2Parser.PacketType.recoverySlice }.map(\.body))
        #expect(!recovery.isEmpty)

        // The engine reads the same file as far, and keeps the same recovery blocks.
        let run = await verify(anchor: volume)
        guard let loading = run.lines.firstIndex(of: "Loading \"\(volume.lastPathComponent)\".")
        else {
            Issue.record("no loading line: \(run.lines)")
            return
        }
        let verdict = run.lines[(loading + 1)...].first {
            $0.hasPrefix("Loaded ") || $0 == "No new packets found"
        }
        #expect(verdict?.hasSuffix(" including \(recovery.count) recovery blocks") == true)
        #expect(!run.lines.contains { $0.hasPrefix("Stopped reading") })
    }

    @Test func aCancelledOpenStopsReadingTheSet() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let par = try await makeSet(in: dir)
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
        let par = try await makeSet(in: dir)
        let data = crafted(prefix: 128 * 1024, index: try Data(contentsOf: par))
        try data.write(to: par)

        // The app's parser gives up inside the headers and never reaches the real packets,
        // and the set it reads from the other files says which file it stopped reading.
        let scan = Par2Parser.scan(data)
        #expect(scan.stoppedAtBudget)
        #expect(scan.packets.isEmpty)
        let set = try Par2Parser.loadSet(anchor: par)
        #expect(set.scanStoppedEarly.map(\.lastPathComponent) == ["set.par2"])

        // So does the engine (it still reads the set's other files), and it says so.
        let lines = await verify(anchor: par).lines
        guard let loading = lines.firstIndex(of: "Loading \"set.par2\".") else {
            Issue.record("no loading line: \(lines)")
            return
        }
        let after = lines[(loading + 1)...]
        guard
            let verdict = after.firstIndex(where: {
                $0.hasPrefix("Loaded ") || $0 == "No new packets found"
            })
        else {
            Issue.record("no verdict: \(lines)")
            return
        }
        #expect(lines[verdict] == "No new packets found")
        #expect(
            lines[(loading + 1)..<verdict].contains {
                $0.hasPrefix("Stopped reading \"set.par2\" early")
            })
    }

    @Test func theEnginesScanHeedsCancelInsideOneLongCandidate() async throws {
        let dir = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        // A thousand bytes of headers that each claim the rest of a 48 MiB file: the engine
        // prints nothing while it hashes them (its progress only moves with the offset), so
        // only a flush inside the hashing can notice a cancel before the scan ends.
        let size = 48 << 20
        var head = Data()
        for offset in stride(from: 0, to: 1024, by: 16) {
            head.append(Par2Parser.packetMagic)
            head.append(le64(size - offset))
        }
        let par = dir.appendingPathComponent("set.par2")
        try head.write(to: par)
        let handle = try FileHandle(forWritingTo: par)
        try handle.truncate(atOffset: UInt64(size))
        try handle.close()

        // Cancel is pressed once the engine says it is loading the file.
        let run = await verify(anchor: par, cancelOnLine: "Loading \"set.par2\".")
        #expect(run.result == PAR2SHIM_CANCELLED)
        // The scan never finished: it did not get as far as saying what it found.
        #expect(!run.lines.contains { $0.hasPrefix("Loaded ") || $0 == "No new packets found" })
        #expect(!run.lines.contains { $0.hasPrefix("Stopped reading") })
    }

    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []
        private var cancelled = false
        let cancelOnLine: String?
        init(cancelOnLine: String?) { self.cancelOnLine = cancelOnLine }
        func append(_ line: String) {
            lock.lock()
            storage.append(line)
            if line == cancelOnLine { cancelled = true }
            lock.unlock()
        }
        var all: [String] {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        var shouldCancel: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
    }

    private func verify(
        anchor: URL, cancelOnLine: String? = nil
    ) async -> (lines: [String], result: Par2ShimResult) {
        let lines = Lines(cancelOnLine: cancelOnLine)
        let result = await withCheckedContinuation {
            (done: CheckedContinuation<Par2ShimResult, Never>) in
            Thread {
                let context = Unmanaged.passUnretained(lines).toOpaque()
                let result = par2shim_repair_vetted(
                    anchor.path, nil, nil, 0, 0, 0, 0,
                    { context, line, _ in
                        guard let context, let line else { return }
                        Unmanaged<Lines>.fromOpaque(context).takeUnretainedValue()
                            .append(String(cString: line))
                    }, context,
                    { context in
                        guard let context else { return 0 }
                        return Unmanaged<Lines>.fromOpaque(context).takeUnretainedValue()
                            .shouldCancel ? 1 : 0
                    }, context, nil, nil)
                done.resume(returning: result)
            }.start()
        }
        return (lines.all, result)
    }
}
