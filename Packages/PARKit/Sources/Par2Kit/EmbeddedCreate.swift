import Foundation
import ModernPARCore
import Par2Cxx

/// PAR2 authoring through the embedded turbo engine (`par2shim_create`). Mirrors the
/// `EmbeddedEngine` verify/repair shape: hot stream, serial queue, `EngineDrainRegistry`
/// gating, cooperative cancellation, and `EngineEvent` output the create window renders with
/// the same machinery as verify. (ARCHITECTURE.md §6; ROADMAP Phase 6)
extension EmbeddedEngine: Par2Creator {
    public func create(_ request: CreateRequest) -> AsyncStream<EngineEvent> {
        let limit = threadLimit
        let observer = shimCallObserver
        let lineObserver = createLineObserver
        return AsyncStream { continuation in
            let token = CancelToken()
            continuation.onTermination = { _ in token.cancel() }
            request.cancel?.onCancel { token.cancel() }
            var onLine: (@Sendable (String) -> Void)? = nil
            if let lineObserver {
                onLine = { line in lineObserver(line, token) }
            }
            let seeLine = onLine
            EngineRunSupport.serialQueue.async {
                EngineDrainRegistry.shared.enter()
                defer { EngineDrainRegistry.shared.leave() }
                // Read when the run starts, not when it was queued.
                Self.runCreate(
                    request: request, threads: limit.threadCount, observer: observer,
                    token: token,
                    continuation: continuation,
                    onLine: seeLine)
                continuation.finish()
            }
        }
    }

    private static func runCreate(
        request: CreateRequest,
        threads: UInt32,
        observer: (@Sendable (ShimCall) -> Void)?,
        token: CancelToken,
        continuation: AsyncStream<EngineEvent>.Continuation,
        onLine: (@Sendable (String) -> Void)?
    ) {
        // Hold the folder grant for the whole run — the recovery files are written into it.
        var stops: [URL] = []
        defer { for url in stops { url.stopAccessingSecurityScopedResource() } }
        if let data = request.folderBookmark, let folder = try? ScopedAccess.resolve(data),
            folder.didStart
        {
            stops.append(folder.url)
        }

        continuation.yield(.docStatusChanged(.creating))

        // Empty files are left out of the set, as the par2 CLI (and the original MacPAR
        // deLuxe, which drove it) does: they hold no data to protect, and PAR2 readers —
        // turbo and par2cmdline alike — cannot tell two empty members of one set apart, so
        // intact data verifies as "wrong name". Sizes are read fresh, the way the engine reads
        // them (`sourceFileSize`), and only a size actually READ as 0 counts: an unreadable or
        // missing file stays in the list, so the engine fails loudly instead of the set
        // silently covering fewer files than the user chose.
        //
        // Every file must lie under the recovery files' folder (the set's root): the engine
        // records each one by cutting the root's length off its path, so a file anywhere else
        // would be stored under a garbled name. The create window builds every path from the
        // root's own spelling; this refuses anything else instead of writing a broken set.
        guard let relativePaths = Self.relativePaths(of: request.files, root: request.parFile)
        else {
            continuation.yield(
                .logLine(
                    "[err] Every file must be inside the folder the recovery files are written to."
                ))
            continuation.yield(.docStatusChanged(.createFailed))
            continuation.yield(
                .finished(.failure(.launchFailed("a file is outside the set's folder"))))
            return
        }
        var files: [URL] = []
        var sizes: [UInt64] = []
        for (url, relativePath) in zip(request.files, relativePaths) {
            let size = CreateRequest.sourceFileSize(of: url)
            if size == 0 {
                continuation.yield(
                    .logLine(
                        "Skipping empty file “\(CreateRequest.displayName(relativePath))” — a 0-byte file has no data to protect."
                    ))
                continue
            }
            files.append(url)
            sizes.append(size ?? 0)
        }
        guard !files.isEmpty, sizes.contains(where: { $0 > 0 }) else {
            continuation.yield(.logLine("[err] No non-empty files to protect."))
            continuation.yield(.docStatusChanged(.createFailed))
            continuation.yield(.finished(.failure(.launchFailed("no files to protect"))))
            return
        }

        let blockSize = request.options.effectiveBlockSize(fileSizes: sizes)
        let sourceBlocks = RecoveryMath.sourceBlockCount(fileSizes: sizes, blockSize: blockSize)
        let recoveryBlocks = RecoveryMath.recoveryBlockCount(
            sourceBlocks: sourceBlocks, redundancyPercent: request.options.redundancyPercent)
        guard recoveryBlocks > 0 else {
            continuation.yield(.logLine("[err] The chosen redundancy produces no recovery data."))
            continuation.yield(.docStatusChanged(.createFailed))
            continuation.yield(.finished(.failure(.launchFailed("zero recovery blocks"))))
            return
        }
        // The build window refuses a count above the block count, but the sizes are read
        // again here and a file may have shrunk since: say so plainly rather than letting
        // the engine reject its parameters.
        let fileCount = request.options.recoveryFileCount
        if let fileCount, fileCount < 1 || fileCount > recoveryBlocks {
            continuation.yield(
                .logLine(
                    "[err] \(Plural.count(fileCount, "recovery file")) \(Plural.word(fileCount, "was", "were")) requested, but the set has \(Plural.count(recoveryBlocks, "recovery block")) to put in them."
                ))
            continuation.yield(.docStatusChanged(.createFailed))
            continuation.yield(.finished(.failure(.launchFailed("too many recovery files"))))
            return
        }

        continuation.yield(
            .logLine(
                "Creating \(request.parFile.lastPathComponent): \(Plural.count(files.count, "file")), block size \(blockSize) bytes, \(sourceBlocks) source + \(Plural.count(recoveryBlocks, "recovery block")) (\(request.options.redundancyPercent)%)\(fileCount.map { ", \(Plural.count($0, "recovery file"))" } ?? "")."
            ))

        // A set already using this name is never this run's to delete. The engine refuses to
        // overwrite it ("Could not create …: File exists"), so that failure must not be cleaned
        // up as if the run had written it — that deleted the existing set.
        let preexisting = existingOutputNames(for: request)

        EngineRunSupport.noteThreadLimit(threads, run: .create, continuation: continuation)
        let bridge = CreateBridge(continuation: continuation, onLine: onLine)
        observer?(ShimCall(operation: .create, threads: threads))
        let result = shimCreate(
            request: request, files: files, blockSize: blockSize,
            recoveryBlocks: UInt32(recoveryBlocks),
            scheme: shimScheme(for: request.options.engineScheme),
            recoveryFiles: UInt32(fileCount ?? 0), threads: threads,
            token: token, bridge: bridge)

        // The engine prints "Done" only once every recovery file is written and closed. Its
        // last cancel points come after that (that line itself, and the shim's final flush),
        // so a Cancel pressed while it wrote the last packets comes back as a cancel over a
        // complete set. Past that point Cancel undoes nothing, as with a late Cancel in
        // extraction: the set is kept and reported as created.
        let complete =
            result == PAR2SHIM_SUCCESS || (result == PAR2SHIM_CANCELLED && bridge.sawDone)
        if !complete && (result == PAR2SHIM_CANCELLED || token.isCancelled) {
            // par2create writes the index + recovery volumes progressively and does NOT unlink
            // them when its should_cancel poll throws — a cancelled create would otherwise
            // litter the user's folder with a partial set. Reclaim them under the held scope.
            cleanupPartialOutput(request: request, keeping: preexisting)
            continuation.yield(.finished(.failure(.cancelled)))
            return
        }
        guard complete else {
            cleanupPartialOutput(request: request, keeping: preexisting)
            continuation.yield(.docStatusChanged(.createFailed))
            continuation.yield(.overallProgress(fraction: 1))
            continuation.yield(
                .finished(
                    .failure(
                        .engine(
                            code: Int32(result.rawValue),
                            message: createMessage(for: result)))))
            return
        }

        continuation.yield(.overallProgress(fraction: 1))
        continuation.yield(.extractionPlaced(request.parFile))
        continuation.yield(.docStatusChanged(.createdSuccessfully))
        continuation.yield(.finished(.success(OperationSummary())))
    }

    /// Each file's path relative to the folder of `root` (the `.par2` being written), compared
    /// byte for byte as the engine does; nil when a file is not strictly inside that folder or
    /// its relative path has an empty, `.` or `..` component.
    static func relativePaths(of files: [URL], root parFile: URL) -> [String]? {
        let folder = parFile.deletingLastPathComponent().path
        let prefix = Array((folder.hasSuffix("/") ? folder : folder + "/").utf8)
        var result: [String] = []
        result.reserveCapacity(files.count)
        for file in files {
            let bytes = Array(file.path.utf8)
            guard bytes.count > prefix.count, bytes.starts(with: prefix) else { return nil }
            let relative = String(decoding: bytes.dropFirst(prefix.count), as: UTF8.self)
            guard SetMemberPaths.shapeProblem(relative) == nil else { return nil }
            result.append(relative)
        }
        return result
    }

    static func shimScheme(for scheme: RecoveryFileLayout.Scheme) -> Par2ShimScheme {
        switch scheme {
        case .variable: return PAR2SHIM_SCHEME_VARIABLE
        case .limited: return PAR2SHIM_SCHEME_LIMITED
        case .uniform: return PAR2SHIM_SCHEME_UNIFORM
        }
    }

    private static func shimCreate(
        request: CreateRequest,
        files: [URL],
        blockSize: UInt64,
        recoveryBlocks: UInt32,
        scheme: Par2ShimScheme,
        recoveryFiles: UInt32,
        threads: UInt32,
        token: CancelToken,
        bridge: CreateBridge
    ) -> Par2ShimResult {
        let bridgeContext = Unmanaged.passUnretained(bridge).toOpaque()
        let tokenContext = Unmanaged.passUnretained(token).toOpaque()
        let argv: [UnsafePointer<CChar>?] = files.map { UnsafePointer(strdup($0.path)) }
        defer {
            for pointer in argv { free(UnsafeMutablePointer(mutating: pointer)) }
        }
        return argv.withUnsafeBufferPointer { buffer in
            par2shim_create(
                request.parFile.path,
                nil,
                buffer.baseAddress,
                files.count,
                blockSize,
                recoveryBlocks,
                scheme,
                recoveryFiles,
                threads,
                0,
                { context, line, isError in
                    guard let context, let line else { return }
                    Unmanaged<CreateBridge>.fromOpaque(context).takeUnretainedValue()
                        .handle(String(cString: line), isError: isError != 0)
                },
                bridgeContext,
                { context in
                    guard let context else { return 0 }
                    return Unmanaged<CancelToken>.fromOpaque(context).takeUnretainedValue()
                        .isCancelled ? 1 : 0
                },
                tokenContext
            )
        }
    }

    /// Names in the output folder that belong to this request's set name: the index
    /// `<stem>.par2` and the recovery volumes par2 names `<stem>.volNNN+MMM.par2`. Source files
    /// (even `.par2`-named ones) are excluded.
    static func existingOutputNames(for request: CreateRequest) -> Set<String> {
        let folder = request.parFile.deletingLastPathComponent()
        let stem = (request.parFile.lastPathComponent as NSString).deletingPathExtension
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path)
        else { return [] }
        // Only sources directly in the output folder can share an output name.
        let sourceNames = Set(
            request.files.filter { $0.deletingLastPathComponent().path == folder.path }
                .map { $0.lastPathComponent })
        return Set(
            names.filter { name in
                name.lowercased().hasSuffix(".par2") && !sourceNames.contains(name)
                    && (name == "\(stem).par2" || name.hasPrefix("\(stem).vol"))
            })
    }

    /// Best-effort removal of a cancelled/failed create's partial output. Source files and the
    /// names in `preexisting` — files that were there before the run, such as an existing set
    /// with the same name, which the engine refuses to overwrite — are untouched. Runs under
    /// the folder scope held by the caller. (Phase 6 review: a cancelled create must not leave
    /// litter behind.) Internal (not private) so the regression test can drive it directly.
    static func cleanupPartialOutput(request: CreateRequest, keeping preexisting: Set<String> = [])
    {
        let folder = request.parFile.deletingLastPathComponent()
        for name in existingOutputNames(for: request).subtracting(preexisting) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    private static func createMessage(for result: Par2ShimResult) -> String {
        switch result {
        case PAR2SHIM_INVALID_ARGS, PAR2SHIM_BAD_PARAMETER:
            return "The engine rejected the create parameters."
        case PAR2SHIM_FILE_IO_ERROR:
            return "A file could not be read or the recovery files could not be written."
        case PAR2SHIM_MEMORY_ERROR:
            return "Not enough memory to create the recovery set."
        default:
            return "The recovery set could not be created (code \(result.rawValue))."
        }
    }
}

/// Serializes the engine's create output (worker threads) into `EngineEvent`s: `Processing: X%`
/// lines drive `overallProgress`; everything else is a log line. (ROADMAP Phase 6)
final class CreateBridge: @unchecked Sendable {
    private let lock = NSLock()
    private let continuation: AsyncStream<EngineEvent>.Continuation
    private let onLine: (@Sendable (String) -> Void)?
    private var lastPermille = -1
    private var done = false

    init(
        continuation: AsyncStream<EngineEvent>.Continuation,
        onLine: (@Sendable (String) -> Void)? = nil
    ) {
        self.continuation = continuation
        self.onLine = onLine
    }

    /// The engine said "Done": it prints that only after writing and closing every file.
    var sawDone: Bool {
        lock.lock()
        defer { lock.unlock() }
        return done
    }

    func handle(_ line: String, isError: Bool) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !isError, trimmed == "Done" {
            lock.lock()
            done = true
            lock.unlock()
        }
        defer { onLine?(trimmed) }
        if let fraction = Self.processingFraction(trimmed) {
            // Yield inside the lock so the lastPermille update and the emit are atomic — keeps
            // progress monotonic if the engine ever reports it from more than one thread.
            lock.lock()
            defer { lock.unlock() }
            let permille = Int((fraction * 1000).rounded())
            guard permille != lastPermille else { return }
            lastPermille = permille
            continuation.yield(.overallProgress(fraction: fraction))
            return
        }
        continuation.yield(.logLine(isError ? "[err] \(trimmed)" : trimmed))
    }

    /// Parses `Processing: 42.7%` → 0.427. Returns nil for non-progress lines.
    private static func processingFraction(_ line: String) -> Double? {
        guard line.hasPrefix("Processing:"), line.hasSuffix("%") else { return nil }
        let number = line.dropFirst("Processing:".count).dropLast().trimmingCharacters(
            in: .whitespaces)
        guard let percent = Double(number) else { return nil }
        return min(1, max(0, percent / 100))
    }
}
