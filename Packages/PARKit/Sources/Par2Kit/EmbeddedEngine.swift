import Foundation
import ModernPARCore
import Par2Cxx

/// The primary PAR2 engine: par2cmdline-turbo embedded in-process behind the Par2Shim C ABI.
/// (ARCHITECTURE.md §0, §1.1, §6; ROADMAP Phase 2)
///
/// `run` starts the operation immediately (the stream is NOT cold — consume it promptly;
/// events buffer until read). The blocking engine call runs on a detached task; Par2Shim's
/// line callback feeds `TurboOutputParser`, whose events are yielded into the stream.
/// Cancelling the consuming task (Cmd-.) trips the cancel token, the shim's next output poll
/// throws inside the engine, and the run unwinds cooperatively.
///
/// All engine runs are SERIALIZED (`EngineRunSupport.serialQueue`): a cancelled run keeps the
/// engine briefly while it unwinds, and a follow-up must never overlap it on the same files.
public final class EmbeddedEngine: PAR2Engine, Sendable {
    /// Engine-level master switch ANDed with `route.autoRepair`. Verify-only callers (e.g.
    /// restored windows, where auto-repair must not fire without consent) use the route flag.
    private let repairsAutomatically: Bool
    /// The "Limit PAR2 processing to N CPU cores" preference (0 = all cores, turbo's
    /// default). Read when each run STARTS — verify, repair and create alike — so a change
    /// in Settings applies to the next run without rebuilding the engine.
    let threadLimit: EngineThreadLimit
    /// Test seam: told the operation and the exact thread count of every shim call, just
    /// before it is made.
    let shimCallObserver: (@Sendable (ShimCall) -> Void)?
    /// Test seam: told every line a create prints, on the engine thread as it prints it, with
    /// the run's cancel token, so a test can press Cancel at an exact point of the run.
    let createLineObserver: (@Sendable (String, CancelToken) -> Void)?

    /// A fixed thread count (0 = all cores).
    public convenience init(repairsAutomatically: Bool = true, threadCount: UInt32 = 0) {
        self.init(
            repairsAutomatically: repairsAutomatically,
            threadLimit: EngineThreadLimit(threadCount: threadCount))
    }

    /// The thread count follows `threadLimit` (the app passes `Settings.threadLimit`).
    public convenience init(repairsAutomatically: Bool = true, threadLimit: EngineThreadLimit) {
        self.init(
            repairsAutomatically: repairsAutomatically, threadLimit: threadLimit,
            shimCallObserver: nil)
    }

    init(
        repairsAutomatically: Bool, threadLimit: EngineThreadLimit,
        shimCallObserver: (@Sendable (ShimCall) -> Void)?,
        createLineObserver: (@Sendable (String, CancelToken) -> Void)? = nil
    ) {
        self.repairsAutomatically = repairsAutomatically
        self.threadLimit = threadLimit
        self.shimCallObserver = shimCallObserver
        self.createLineObserver = createLineObserver
    }

    public func run(_ route: SessionRoute) -> AsyncStream<EngineEvent> {
        let repairs = repairsAutomatically && route.autoRepair
        let limit = threadLimit
        let observer = shimCallObserver
        return AsyncStream { continuation in
            let token = CancelToken()
            continuation.onTermination = { _ in token.cancel() }
            // Straight onto the serial queue — wrapping in Task.detached + queue.sync would
            // pin a width-limited Swift Concurrency pool thread for the whole run.
            EngineRunSupport.serialQueue.async {
                // Quit gating: a cancelled run owns its files until it unwinds.
                EngineDrainRegistry.shared.enter()
                defer { EngineDrainRegistry.shared.leave() }
                // The limit is read here, when the run starts (a run queued behind another
                // window's follows a Settings change made while it waited).
                Self.execute(
                    route: route, repairs: repairs, threads: limit.threadCount, observer: observer,
                    token: token, continuation: continuation)
                continuation.finish()
            }
        }
    }

    // MARK: - Blocking engine drive (off the main actor)

    private static func execute(
        route: SessionRoute,
        repairs: Bool,
        threads: UInt32,
        observer: (@Sendable (ShimCall) -> Void)?,
        token: CancelToken,
        continuation: AsyncStream<EngineEvent>.Continuation
    ) {
        guard route.mode == .verifyRepair else {
            continuation.yield(.finished(.failure(.notImplemented)))
            return
        }
        let scopes = EngineRunSupport.beginScopes(for: route)
        defer { scopes.end() }
        guard let anchor = scopes.anchor else {
            continuation.yield(
                .finished(.failure(.launchFailed("session has no .par2 anchor bookmark"))))
            return
        }

        let roster = EngineRunSupport.paintRoster(anchor: anchor, continuation: continuation)
        if let rejection = roster.rejection {
            // The engine runs IN-PROCESS: a set it cannot survive must never reach it.
            continuation.yield(.finished(.failure(.launchFailed(rejection))))
            return
        }
        if EngineRunSupport.stopsForDefect(
            repairing: repairs, roster: roster, continuation: continuation)
        {
            return
        }
        continuation.yield(.docStatusChanged(.checking))
        EngineRunSupport.noteThreadLimit(
            threads, run: repairs ? .verifyAndRepair : .verify, continuation: continuation)
        EngineRunSupport.warnIfFolderUnreadable(
            route: route, anchor: anchor, continuation: continuation)

        let bridge = LineBridge(
            parser: TurboOutputParser(
                fileIDsByName: roster.fileIDsByName, blockCounts: roster.blockCounts,
                duplicateBlockCounts: roster.duplicateBlockCounts,
                nonRecoveryIDs: roster.nonRecoveryIDs, repairsAutomatically: repairs),
            continuation: continuation)
        observer?(ShimCall(operation: repairs ? .repair : .verify, threads: threads))
        let vet = TargetVet(anchor: anchor, expected: roster.targetNames)
        let result = Self.shimRepair(
            anchor: anchor, repair: repairs, threads: threads, token: token, bridge: bridge,
            vet: vet, targetNames: roster.targetNames)

        if result == PAR2SHIM_REFUSED {
            let reason = vet.refusal ?? "the PAR2 engine's target files were refused"
            continuation.yield(.logLine("[err] \(reason)"))
            continuation.yield(.finished(.failure(.launchFailed(reason))))
            return
        }
        EngineRunSupport.finish(
            code: Int32(result.rawValue),
            wasCancelled: result == PAR2SHIM_CANCELLED,
            bridge: bridge,
            continuation: continuation)
    }

    private static func shimRepair(
        anchor: URL, repair: Bool, threads: UInt32, token: CancelToken, bridge: LineBridge,
        vet: TargetVet, targetNames: [String]
    ) -> Par2ShimResult {
        let bridgeContext = Unmanaged.passUnretained(bridge).toOpaque()
        let tokenContext = Unmanaged.passUnretained(token).toOpaque()
        let vetContext = Unmanaged.passUnretained(vet).toOpaque()
        let extras = EngineRunSupport.extraFiles(near: anchor, targetNames: targetNames)
        var argv: [UnsafePointer<CChar>?] = extras.map { UnsafePointer(strdup($0.path)) }
        defer {
            for pointer in argv { free(UnsafeMutablePointer(mutating: pointer)) }
        }
        return argv.withUnsafeBufferPointer { buffer in
            par2shim_repair_vetted(
                anchor.path,
                nil,
                buffer.baseAddress,
                extras.count,
                threads,
                0,
                repair ? 1 : 0,
                { context, line, isError in
                    guard let context, let line else { return }
                    Unmanaged<LineBridge>.fromOpaque(context).takeUnretainedValue()
                        .handle(String(cString: line), isError: isError != 0)
                },
                bridgeContext,
                { context in
                    guard let context else { return 0 }
                    return Unmanaged<CancelToken>.fromOpaque(context).takeUnretainedValue()
                        .isCancelled
                        ? 1 : 0
                },
                tokenContext,
                TargetVet.callback,
                vetContext
            )
        }
    }
}

/// One call into the turbo shim, as the test seam sees it.
struct ShimCall: Sendable, Equatable {
    enum Operation: Sendable, Equatable { case verify, repair, create }
    let operation: Operation
    let threads: UInt32
}

/// Vets the target paths the engine reports before it touches any of them (vendor patch 18),
/// and keeps the reason when it refuses them. Called once, on the engine thread, while the
/// run's caller waits in the shim.
final class TargetVet: @unchecked Sendable {
    private let anchor: URL
    private let expected: [String]
    private let lock = NSLock()
    private var reason: String?

    init(anchor: URL, expected: [String]) {
        self.anchor = anchor
        self.expected = expected
    }

    /// True when the engine may go on.
    func vet(basePath: [UInt8]?, paths: [[UInt8]?]) -> Bool {
        let problem = EngineRunSupport.engineTargetProblem(
            anchor: anchor, basePath: basePath, paths: paths, expected: expected)
        lock.lock()
        reason = problem
        lock.unlock()
        return problem == nil
    }

    var refusal: String? {
        lock.lock()
        defer { lock.unlock() }
        return reason
    }

    /// The shim callback; its context is an unretained `TargetVet`. Paths go on as the
    /// engine's bytes: a name that is not UTF-8 is still a name (see `engineTargetProblem`).
    static let callback: Par2ShimVetTargets = { context, basePath, paths, count in
        guard let context else { return 1 }
        func bytes(_ path: UnsafePointer<CChar>?) -> [UInt8]? {
            path.map { Array(UnsafeRawBufferPointer(start: $0, count: strlen($0))) }
        }
        let names = (0..<count).map { bytes(paths?[$0]) }
        let vet = Unmanaged<TargetVet>.fromOpaque(context).takeUnretainedValue()
        return vet.vet(basePath: bytes(basePath), paths: names) ? 0 : 1
    }
}

/// Set by `onTermination`, polled by the shim on engine threads.
final class CancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

/// Serializes engine output lines (which arrive on multiple engine threads) into the parser
/// and forwards the resulting events to the stream continuation (which is thread-safe).
final class LineBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var parser: TurboOutputParser
    private let continuation: AsyncStream<EngineEvent>.Continuation
    private var lastError: String?

    init(parser: TurboOutputParser, continuation: AsyncStream<EngineEvent>.Continuation) {
        self.parser = parser
        self.continuation = continuation
    }

    func handle(_ line: String, isError: Bool) {
        lock.lock()
        let events = parser.consume(line, isError: isError)
        // "INFO:" lines are notices the engine writes to stderr for every member name it
        // translates (a Windows slash, a control byte): never the reason a run failed.
        if isError, !line.allSatisfy(\.isWhitespace), !line.hasPrefix("INFO:") {
            lastError = line
        }
        lock.unlock()
        for event in events {
            continuation.yield(event)
        }
    }

    /// The last non-blank line the engine wrote to its error stream, notices left out: on a
    /// run it refused (a malformed set), the reason.
    var lastErrorLine: String? {
        lock.lock()
        defer { lock.unlock() }
        return lastError
    }

    var repairedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return parser.repairedCount
    }

    var unrecoverableCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return parser.unrecoverableCount
    }

    var recoverableCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return parser.recoverableCount
    }
}
