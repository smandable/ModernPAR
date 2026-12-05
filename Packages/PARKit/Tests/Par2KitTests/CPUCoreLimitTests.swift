import Foundation
import ModernPARCore
import Testing

@testable import Par2Kit

/// The "Limit PAR2 processing to N CPU cores" preference reaches turbo for all three PAR2
/// operations, is read when each run starts (one engine, built once, follows the setting),
/// and a limited run still produces the right result.
struct CPUCoreLimitTests {

    /// Records every shim call the engine makes.
    final class ShimCalls: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [ShimCall] = []

        func record(_ call: ShimCall) {
            lock.lock()
            calls.append(call)
            lock.unlock()
        }

        var all: [ShimCall] {
            lock.lock()
            defer { lock.unlock() }
            return calls
        }
    }

    private func stageFixture() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cores-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for file in try FileManager.default.contentsOfDirectory(
            at: EmbeddedEngineTests.fixtureDir, includingPropertiesForKeys: nil)
        {
            try FileManager.default.copyItem(
                at: file, to: dir.appendingPathComponent(file.lastPathComponent))
        }
        return dir
    }

    private func route(in dir: URL) throws -> SessionRoute {
        SessionRoute(
            mode: .verifyRepair,
            folderBookmark: try? ScopedAccess.bookmark(for: dir),
            anchorBookmark: try ScopedAccess.bookmark(for: dir.appendingPathComponent("set.par2")))
    }

    private func collect(_ stream: AsyncStream<EngineEvent>) async -> [EngineEvent] {
        var events: [EngineEvent] = []
        for await event in stream { events.append(event) }
        return events
    }

    private func reached(_ status: DocStatus, in events: [EngineEvent]) -> Bool {
        events.contains {
            if case .docStatusChanged(let reached) = $0 { return reached == status }
            return false
        }
    }

    private func logLines(_ events: [EngineEvent]) -> [String] {
        events.compactMap {
            if case .logLine(let line) = $0 { return line }
            return nil
        }
    }

    @Test func theConfiguredCountReachesTheShimForVerifyRepairAndCreate() async throws {
        let dir = try stageFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let limit = EngineThreadLimit(threadCount: 3)
        let calls = ShimCalls()
        let engine = EmbeddedEngine(
            repairsAutomatically: true, threadLimit: limit,
            shimCallObserver: { calls.record($0) })

        // Verify only (the route's consent flag off).
        var verifyRoute = try route(in: dir)
        verifyRoute.autoRepair = false
        let verify = await collect(engine.run(verifyRoute))
        #expect(reached(.allFilesOK, in: verify))

        // Repair: damage a file, then run with repair allowed.
        let victim = dir.appendingPathComponent("file-a.bin")
        let original = try Data(contentsOf: victim)
        var damaged = original
        for i in 0..<1200 { damaged[i] ^= 0x5A }
        try damaged.write(to: victim)
        let repair = await collect(engine.run(try route(in: dir)))
        #expect(reached(.restoredSuccessfully, in: repair))
        #expect(try Data(contentsOf: victim) == original)

        // Create.
        let source = dir.appendingPathComponent("payload.bin")
        try Data((0..<(1 << 20)).map { _ in UInt8.random(in: .min ... .max) }).write(to: source)
        let parFile = dir.appendingPathComponent("payload.par2")
        let create = await collect(
            engine.create(
                CreateRequest(
                    parFile: parFile, files: [source], options: CreateOptions(),
                    folderBookmark: try? ScopedAccess.bookmark(for: dir))))
        #expect(reached(.createdSuccessfully, in: create))

        #expect(
            calls.all == [
                ShimCall(operation: .verify, threads: 3),
                ShimCall(operation: .repair, threads: 3),
                ShimCall(operation: .create, threads: 3),
            ])
        // Each limited run says so in the par output.
        for events in [verify, repair, create] {
            #expect(logLines(events).contains { $0.hasPrefix("Using 3 of the ") })
        }
    }

    @Test func aChangeAppliesToTheNextRunOfTheSameEngine() async throws {
        let dir = try stageFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let limit = EngineThreadLimit()
        let calls = ShimCalls()
        let engine = EmbeddedEngine(
            repairsAutomatically: false, threadLimit: limit,
            shimCallObserver: { calls.record($0) })

        let unlimited = await collect(engine.run(try route(in: dir)))
        limit.set(threadCount: 1)
        let oneCore = await collect(engine.run(try route(in: dir)))
        limit.set(threadCount: 0)
        _ = await collect(engine.run(try route(in: dir)))

        #expect(calls.all.map(\.threads) == [0, 1, 0])
        #expect(reached(.allFilesOK, in: oneCore))
        // No limit, no note: the default run's output is unchanged.
        #expect(!logLines(unlimited).contains { $0.hasPrefix("Using ") })
        #expect(logLines(oneCore).contains { $0.hasPrefix("Using 1 of the ") })
    }

    @Test func theHelperEnginePassesTheLimitAsTurboFlags() {
        #expect(
            ArgumentBuilder.verifyRepair(par2Path: "/s.par2", repair: true, threads: 1)
                == ["r", "-t1", "-T1", "--", "/s.par2"])
        #expect(
            ArgumentBuilder.verifyRepair(par2Path: "/s.par2", repair: false, threads: 4)
                == ["v", "-t4", "--", "/s.par2"])
        #expect(
            ArgumentBuilder.verifyRepair(par2Path: "/s.par2", repair: false)
                == ["v", "--", "/s.par2"])
    }
}
