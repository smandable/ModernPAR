import Foundation
import ModernPARCore
import Testing

@testable import Par2Kit

/// The "Limit the CPU cores PAR2 uses" preference reaches turbo for all three PAR2
/// operations, is read when each run starts — not when it is queued — (one engine, built
/// once, follows the setting), and a limited run still produces the right result.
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
        // The par output says what the limit does to each run: nothing for a verify at 2 or
        // more (turbo reads two files at a time regardless), the compute pool otherwise.
        #expect(!logLines(verify).contains { $0.contains("Limit the CPU cores PAR2 uses") })
        #expect(logLines(repair).contains { $0.hasPrefix("A repair computes on 3 of the ") })
        #expect(logLines(create).contains { $0.hasPrefix("Computing recovery data on 3 of the ") })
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
        #expect(!logLines(unlimited).contains { $0.contains("Limit the CPU cores PAR2 uses") })
        #expect(logLines(oneCore).contains { $0.hasPrefix("Reading one file at a time") })
    }

    @Test func aRunQueuedBehindAnotherReadsTheLimitWhenItStarts() async throws {
        let dir = try stageFixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let limit = EngineThreadLimit(threadCount: 4)
        let calls = ShimCalls()
        let engine = EmbeddedEngine(
            repairsAutomatically: false, threadLimit: limit,
            shimCallObserver: { calls.record($0) })

        // Another window's run holds the engine queue while this one is requested.
        let release = DispatchSemaphore(value: 0)
        EngineRunSupport.serialQueue.async { release.wait() }
        let verify = engine.run(try route(in: dir))
        let parFile = dir.appendingPathComponent("queued.par2")
        let create = engine.create(
            CreateRequest(
                parFile: parFile, files: [dir.appendingPathComponent("file-a.bin")],
                options: CreateOptions(), folderBookmark: try? ScopedAccess.bookmark(for: dir)))
        // Settings changes while both wait.
        limit.set(threadCount: 1)
        release.signal()
        _ = await collect(verify)
        _ = await collect(create)

        #expect(
            calls.all == [
                ShimCall(operation: .verify, threads: 1), ShimCall(operation: .create, threads: 1),
            ])
    }

    @Test func theParOutputNoteSaysWhatTheLimitChanges() {
        let note = EngineRunSupport.threadLimitNote
        // Every core: no note for any run.
        for run in [EngineRunSupport.LimitedRun.verify, .verifyAndRepair, .create] {
            #expect(note(0, run, 10) == nil)
        }
        let source = " (Settings ▸ Other ▸ Limit the CPU cores PAR2 uses)."
        // A verify reads two files at a time unless the limit is 1.
        #expect(note(1, .verify, 10) == "Reading one file at a time" + source)
        #expect(note(2, .verify, 10) == nil)
        #expect(note(8, .verify, 10) == nil)
        #expect(
            note(4, .verifyAndRepair, 10) == "A repair computes on 4 of the 10 CPU cores" + source)
        #expect(
            note(1, .verifyAndRepair, 10)
                == "Reading one file at a time; a repair computes on 1 of the 10 CPU cores"
                + source)
        #expect(note(2, .create, 10) == "Computing recovery data on 2 of the 10 CPU cores" + source)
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
