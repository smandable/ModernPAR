import CryptoKit
import Darwin
import Foundation
import zlib

/// How a checksum-file check ended when not every file matched: the counts behind the
/// status line. (`DocStatus.checksumMismatch`)
public struct ChecksumTally: Sendable, Hashable {
    /// Present, but the content does not match the recorded checksum.
    public var damaged = 0
    /// Not there (or not a plain file).
    public var missing = 0
    /// There, but it could not be read to the end.
    public var unreadable = 0
    /// Listed under a name that leads outside the checksum file's folder, so never read.
    public var notChecked = 0
    /// Lines of the checksum file that are neither an entry, a comment nor blank. Any one of
    /// them may name a file that was never checked, so the result cannot be all correct.
    public var linesNotUnderstood = 0

    public init(
        damaged: Int = 0, missing: Int = 0, unreadable: Int = 0, notChecked: Int = 0,
        linesNotUnderstood: Int = 0
    ) {
        self.damaged = damaged
        self.missing = missing
        self.unreadable = unreadable
        self.notChecked = notChecked
        self.linesNotUnderstood = linesNotUnderstood
    }

    public var isClean: Bool {
        damaged == 0 && missing == 0 && unreadable == 0 && notChecked == 0
            && linesNotUnderstood == 0
    }

    /// Some file is damaged or missing — the files do not match the list. Without that, the
    /// check only failed to cover every file (unreadable, not followed, lines not understood).
    public var hasMismatch: Bool { damaged > 0 || missing > 0 }

    /// The status line for this outcome: what went wrong first, then the counts.
    public var statusLine: String {
        hasMismatch
            ? "Files do not match their checksums: \(summary)."
            : "Not every file could be checked: \(summary)."
    }

    /// "2 damaged, 1 missing" — only the counts that are not zero.
    public var summary: String {
        var parts: [String] = []
        if damaged > 0 { parts.append("\(damaged.formatted()) damaged") }
        if missing > 0 { parts.append("\(missing.formatted()) missing") }
        if unreadable > 0 { parts.append("\(unreadable.formatted()) unreadable") }
        if notChecked > 0 { parts.append("\(notChecked.formatted()) not checked") }
        if linesNotUnderstood > 0 {
            parts.append(
                linesNotUnderstood == 1
                    ? "1 line not understood"
                    : "\(linesNotUnderstood.formatted()) lines not understood")
        }
        return parts.joined(separator: ", ")
    }
}

/// Checks the files an SFV or MD5 file lists against their recorded checksums. Verify only:
/// a checksum file carries nothing to repair with. Streams the same `EngineEvent`s as the PAR
/// engines, so the set window renders the check with its usual machinery; `EngineRouter`
/// sends it every route anchored on a `.sfv` or `.md5`.
///
/// One file at a time, in list order, on one serial queue shared by every window: hashing is
/// bound by the disk far more than by the CPU (MD5 runs at several hundred MB/s on one core,
/// CRC-32 faster), and reading several files at once makes a spinning or network disk seek
/// between them. Each file streams through one reused buffer, with the cancel flag checked
/// before every chunk.
public final class ChecksumEngine: PAR2Engine, Sendable {
    let chunkSize: Int
    /// Called on the engine queue after each chunk is hashed, before the cancel flag is
    /// checked again, with the run's flag. Tests hold a run part-way through a file with it.
    let chunkHook: (@Sendable (ChecksumCancelToken) -> Void)?

    public init() {
        chunkSize = 1 << 20
        chunkHook = nil
    }

    /// Tests use a small chunk to see a file part-way through.
    init(chunkSize: Int, chunkHook: (@Sendable (ChecksumCancelToken) -> Void)? = nil) {
        self.chunkSize = max(1, chunkSize)
        self.chunkHook = chunkHook
    }

    static let queue = DispatchQueue(
        label: "org.modernpar.checksum-engine", qos: .userInitiated)

    /// Per-file problem lines in the log stop here; the status line and the rows carry
    /// the rest.
    static let maxProblemLines = 200

    public func run(_ route: SessionRoute) -> AsyncStream<EngineEvent> {
        let chunkSize = chunkSize
        let chunkHook = chunkHook
        return AsyncStream { continuation in
            let token = ChecksumCancelToken()
            continuation.onTermination = { _ in token.cancel() }
            Self.queue.async {
                EngineDrainRegistry.shared.enter()
                defer { EngineDrainRegistry.shared.leave() }
                Self.execute(
                    route: route, token: token, chunkSize: chunkSize,
                    onChunk: { _ in chunkHook?(token) }
                ) {
                    continuation.yield($0)
                }
                continuation.finish()
            }
        }
    }

    // MARK: - Blocking drive (engine queue)

    static func execute(
        route: SessionRoute, token: ChecksumCancelToken, chunkSize: Int,
        onChunk: (Int) -> Void = { _ in }, emit: (EngineEvent) -> Void
    ) {
        guard route.mode == .verifyRepair else {
            emit(.finished(.failure(.notImplemented)))
            return
        }
        var scopeStops: [URL] = []
        defer { for url in scopeStops { url.stopAccessingSecurityScopedResource() } }
        if let data = route.folderBookmark, let folder = try? ScopedAccess.resolve(data),
            folder.didStart
        {
            scopeStops.append(folder.url)
        }
        var anchor: URL?
        if let data = route.anchorBookmark, let resolved = try? ScopedAccess.resolve(data) {
            anchor = resolved.url
            if resolved.didStart { scopeStops.append(resolved.url) }
        }
        guard let anchor else {
            emit(.finished(.failure(.launchFailed("session has no anchor bookmark"))))
            return
        }
        let list: ChecksumList
        do {
            list = try ChecksumFileParser.load(anchor)
        } catch {
            let reason =
                (error as? ChecksumFileError)
                ?? .unreadable(error.localizedDescription)
            emit(.docStatusChanged(.notChecksumFile))
            emit(.logLine(reason.message(fileName: anchor.lastPathComponent)))
            emit(.finished(.failure(.launchFailed("the checksum file could not be used"))))
            return
        }
        check(
            list, inFolder: anchor.deletingLastPathComponent(), token: token,
            chunkSize: chunkSize, onChunk: onChunk, emit: emit)
    }

    /// Checks `list` against the files in `folder`. Emits the roster, per-file statuses,
    /// progress, the verdict and `.finished`.
    static func check(
        _ list: ChecksumList, inFolder folder: URL, token: ChecksumCancelToken,
        chunkSize: Int, onChunk: (Int) -> Void = { _ in }, emit: (EngineEvent) -> Void
    ) {
        let entries = list.entries
        emit(.scanningStarted(totalFiles: entries.count))
        // Paint the list at once; sizes follow once every file has been looked up.
        emit(.filesDiscovered(entries.map { FileEntry(id: $0.id, name: $0.name) }))
        emit(.docStatusChanged(.checking))

        // POSIX realpath, not Foundation's: `/var` and `/tmp` are themselves symlinks, and
        // a listed file must be judged against the folder's real path.
        guard let base = ChecksumFileIO.realPath(folder.path) else {
            emit(.logLine("Could not reach the folder of the checksum file."))
            emit(.docStatusChanged(.internalError))
            emit(.finished(.failure(.engine(code: 1, message: "folder unreachable"))))
            return
        }

        // ── Look every file up (cheap next to hashing, and it gives byte progress) ──────
        var lookups: [ChecksumFileIO.Lookup] = []
        lookups.reserveCapacity(entries.count)
        for entry in entries {
            if token.isCancelled {
                emit(.finished(.failure(.cancelled)))
                return
            }
            guard let path = entry.relativePath else {
                lookups.append(.outside)
                continue
            }
            lookups.append(ChecksumFileIO.lookUp(path, inBase: base))
        }
        emit(
            .filesDiscovered(
                zip(entries, lookups).map { entry, lookup in
                    FileEntry(id: entry.id, name: entry.name, sizeBytes: lookup.size ?? 0)
                }))

        // A file listed twice is read once.
        var uniqueBytes: UInt64 = 0
        var counted: Set<String> = []
        for lookup in lookups {
            if case .file(let path, let size, _) = lookup, counted.insert(path).inserted {
                uniqueBytes &+= size
            }
        }
        var progress = ProgressMeter(totalBytes: uniqueBytes, totalFiles: entries.count)

        // ── Hash ────────────────────────────────────────────────────────────────────────
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        var digests: [String: ChecksumFileIO.Digest] = [:]
        var tally = ChecksumTally(linesNotUnderstood: list.skippedLines)
        var filesRead = 0
        var bytesRead: UInt64 = 0
        var problemLines = 0
        func problem(_ line: String) {
            problemLines += 1
            if problemLines <= maxProblemLines { emit(.logLine(line)) }
        }

        for (entry, lookup) in zip(entries, lookups) {
            if token.isCancelled {
                emit(.finished(.failure(.cancelled)))
                return
            }
            let status: FileStatus
            switch lookup {
            case .outside:
                status = .notInSet
                tally.notChecked += 1
                problem("Not checked: “\(entry.name)” leads outside the checksum file's folder.")
            case .missing:
                status = .unrecoverableMissing
                tally.missing += 1
                problem("Missing: \(entry.name)")
            case .unreadable(let reason):
                status = .possibleError
                tally.unreadable += 1
                problem("Could not read \(entry.name): \(reason)")
            case .file(let path, let size, let identity):
                let digest: ChecksumFileIO.Digest
                if let known = digests[path] {
                    digest = known
                } else {
                    // Only a file that takes more than one read shows "Checking": for a list
                    // of small files it would double the events the window folds, and flash
                    // too briefly to read.
                    if size > UInt64(chunkSize) {
                        emit(.fileStatusChanged(id: entry.id, status: .checking))
                    }
                    filesRead += 1
                    digest = ChecksumFileIO.digest(
                        ofFileAt: path, expecting: identity, format: list.format,
                        buffer: &buffer, token: token
                    ) {
                        bytesRead &+= UInt64($0)
                        if let fraction = progress.advance(bytes: $0) {
                            emit(.overallProgress(fraction: fraction))
                        }
                        onChunk($0)
                    }
                    if case .cancelled = digest {
                        emit(.finished(.failure(.cancelled)))
                        return
                    }
                    digests[path] = digest
                }
                switch digest {
                case .value(let actual) where actual == entry.expected:
                    status = .ok
                case .value(let actual):
                    status = .unrecoverableCorrupt
                    tally.damaged += 1
                    problem(
                        "Bad checksum: \(entry.name) (expected \(entry.expected.hex), found \(actual.hex))"
                    )
                case .missing:
                    status = .unrecoverableMissing
                    tally.missing += 1
                    problem("Missing: \(entry.name)")
                case .unreadable(let reason):
                    status = .possibleError
                    tally.unreadable += 1
                    problem("Could not read \(entry.name): \(reason)")
                case .cancelled:
                    return  // handled above
                }
            }
            emit(.fileStatusChanged(id: entry.id, status: status))
            if let fraction = progress.fileDone() { emit(.overallProgress(fraction: fraction)) }
        }

        if problemLines > maxProblemLines {
            emit(
                .logLine(
                    "… and \((problemLines - maxProblemLines).formatted()) more files with problems."
                ))
        }
        if list.skippedLines > 0, let first = list.firstSkippedLine {
            let lines = list.skippedLines == 1 ? "1 line" : "\(list.skippedLines.formatted()) lines"
            emit(
                .logLine(
                    "\(lines) of the checksum file \(list.skippedLines == 1 ? "is" : "are") not a checksum entry, a comment or blank (first: line \(first)), so a listed file may not have been checked."
                ))
        }
        if filesRead > 0 {
            let bytes = ByteCountFormatter.string(
                fromByteCount: Int64(clamping: bytesRead), countStyle: .file)
            emit(.logLine("Read \(ChecksumList.files(filesRead)) (\(bytes))."))
        }
        emit(.overallProgress(fraction: 1))
        if tally.isClean {
            emit(.docStatusChanged(.allFilesOK))
            emit(.logLine("All \(ChecksumList.files(entries.count)) are correct."))
        } else {
            emit(.docStatusChanged(.checksumMismatch(tally)))
            emit(.logLine("Checked \(ChecksumList.files(entries.count)): \(tally.summary)."))
        }
        emit(.finished(.success(OperationSummary(stillMissing: tally.missing))))
    }

    /// Byte-weighted progress, falling back to file counts when the files hold no bytes.
    /// Reports a new fraction only when it moved by a thousandth, so a 50 GB file does not
    /// flood the window with events.
    private struct ProgressMeter {
        let totalBytes: UInt64
        let totalFiles: Int
        var bytes: UInt64 = 0
        var files = 0
        var lastReported = 0.0

        init(totalBytes: UInt64, totalFiles: Int) {
            self.totalBytes = totalBytes
            self.totalFiles = max(1, totalFiles)
        }

        mutating func advance(bytes count: Int) -> Double? {
            bytes &+= UInt64(count)
            return next()
        }

        mutating func fileDone() -> Double? {
            files += 1
            return next()
        }

        private mutating func next() -> Double? {
            let fraction =
                totalBytes > 0
                ? min(1, Double(bytes) / Double(totalBytes))
                : Double(files) / Double(totalFiles)
            guard fraction - lastReported >= 0.001 else { return nil }
            lastReported = fraction
            return fraction
        }
    }
}

/// The cancel flag a checksum run polls between chunks.
final class ChecksumCancelToken: @unchecked Sendable {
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

/// The file system work of a checksum check, in POSIX terms: every listed file is resolved
/// to its real path and must stay inside the checksum file's folder, and only regular files
/// are opened (never followed through a last-component symlink, never a FIFO that would
/// block the read). The file opened must be the one the lookup judged: its device and inode
/// are compared, so a folder or symlink swapped in on the way after the containment check
/// cannot point the read somewhere else.
enum ChecksumFileIO {
    /// Which file a path named when it was looked up.
    struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
        }
    }

    enum Lookup: Equatable {
        case file(path: String, size: UInt64, identity: Identity)
        case missing
        case unreadable(String)
        /// The name, or a symlink on its way, leads outside the folder.
        case outside

        var size: UInt64? {
            if case .file(_, let size, _) = self { return size }
            return nil
        }
    }

    enum Digest: Equatable {
        case value(ChecksumValue)
        case missing
        case unreadable(String)
        case cancelled
    }

    /// `realpath(3)`, or nil when the path does not resolve.
    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Finds `relative` inside `base` (a real path). Symlinks are followed, but the file
    /// they reach must still be inside `base`.
    static func lookUp(_ relative: String, inBase base: String) -> Lookup {
        let candidate = base + "/" + relative
        guard let resolved = realPath(candidate) else {
            switch errno {
            case EACCES, EPERM: return .unreadable(String(cString: strerror(errno)))
            default: return .missing
            }
        }
        // Byte for byte: both are real paths, and a folder whose name starts with a combining
        // mark must not read as outside.
        guard SetMemberPaths.isInside(resolved, base, allowingRoot: false) else { return .outside }
        var info = stat()
        guard stat(resolved, &info) == 0 else {
            return errno == EACCES || errno == EPERM
                ? .unreadable(String(cString: strerror(errno))) : .missing
        }
        // A folder or a device under a listed name is not the listed file.
        guard info.st_mode & S_IFMT == S_IFREG else { return .missing }
        return .file(path: resolved, size: UInt64(max(0, info.st_size)), identity: Identity(info))
    }

    /// Opens `path` for reading if it is a regular file. O_NONBLOCK keeps a FIFO swapped in
    /// since the lookup from blocking the open; O_NOFOLLOW refuses a symlink swapped in at
    /// the last component (unless `followingLink`), and `expecting` refuses any other file
    /// that a change further up the path put there.
    private static func openRegularFile(
        _ path: String, followingLink: Bool = false, expecting identity: Identity? = nil
    ) -> Result<Int32, OpenFailure> {
        let flags = O_RDONLY | O_NONBLOCK | O_CLOEXEC | (followingLink ? 0 : O_NOFOLLOW)
        let fd = open(path, flags)
        guard fd >= 0 else {
            let code = errno
            switch code {
            case ENOENT, ENOTDIR, ELOOP: return .failure(.missing)
            default: return .failure(.unreadable(String(cString: strerror(code))))
            }
        }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            return .failure(.missing)
        }
        if let identity, Identity(info) != identity {
            close(fd)
            return .failure(.unreadable("it was replaced while being checked"))
        }
        // Regular files ignore O_NONBLOCK, but clear it so reads behave the plain way.
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        return .success(fd)
    }

    private enum OpenFailure: Error {
        case missing
        case unreadable(String)
    }

    /// Streams the file through `buffer`, reporting each chunk's size. `identity` is what
    /// `lookUp` saw at `path`; a different file there now is not read.
    static func digest(
        ofFileAt path: String, expecting identity: Identity, format: ChecksumFormat,
        buffer: inout [UInt8], token: ChecksumCancelToken, onChunk: (Int) -> Void
    ) -> Digest {
        let fd: Int32
        switch openRegularFile(path, expecting: identity) {
        case .success(let opened): fd = opened
        case .failure(.missing): return .missing
        case .failure(.unreadable(let reason)): return .unreadable(reason)
        }
        defer { close(fd) }
        var crc = crc32(0, nil, 0)
        var md5 = Insecure.MD5()
        let capacity = buffer.count
        while true {
            if token.isCancelled { return .cancelled }
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                while true {
                    let n = read(fd, raw.baseAddress, capacity)
                    if n < 0, errno == EINTR { continue }
                    return n
                }
            }
            if count < 0 { return .unreadable(String(cString: strerror(errno))) }
            if count == 0 { break }
            buffer.withUnsafeBytes { raw in
                let chunk = UnsafeRawBufferPointer(rebasing: raw[0..<count])
                switch format {
                case .sfv:
                    crc = crc32(
                        crc, chunk.baseAddress?.assumingMemoryBound(to: Bytef.self), uInt(count))
                case .md5:
                    md5.update(bufferPointer: chunk)
                }
            }
            onChunk(count)
        }
        switch format {
        case .sfv:
            return .value(.crc32(UInt32(truncatingIfNeeded: crc)))
        case .md5:
            return .value(.md5(MD5Digest(bytes: Data(md5.finalize()))!))
        }
    }

    /// Reads a whole regular file of at most `limit` bytes. The checksum file itself may be
    /// read through a symlink. The names it lists are looked up beside the file the link
    /// points to: the session and the engine reach the anchor through bookmarks, and
    /// resolving a bookmark resolves the link.
    static func readRegularFile(at path: String, limit: Int) throws -> Data {
        let fd: Int32
        switch openRegularFile(path, followingLink: true) {
        case .success(let opened): fd = opened
        case .failure(.missing): throw ChecksumFileError.unreadable("it is not a plain file")
        case .failure(.unreadable(let reason)): throw ChecksumFileError.unreadable(reason)
        }
        defer { close(fd) }
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 64 << 10)
        while true {
            let count = chunk.withUnsafeMutableBytes { raw -> Int in
                while true {
                    let n = read(fd, raw.baseAddress, raw.count)
                    if n < 0, errno == EINTR { continue }
                    return n
                }
            }
            if count < 0 { throw ChecksumFileError.unreadable(String(cString: strerror(errno))) }
            if count == 0 { break }
            data.append(contentsOf: chunk[0..<count])
            if data.count > limit { throw ChecksumFileError.tooLarge }
        }
        return data
    }
}
