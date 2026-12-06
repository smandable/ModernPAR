import CryptoKit
import Foundation
import os

/// Bounds how many files one PAR1 run holds open at once. A set may protect 255 files and
/// carry 99 volumes, and every one of them is read (or written) on each pass over the data;
/// a Mac app starts with a soft limit of 256 descriptors and already holds dozens.
///
/// Policy: a run tells the pool, before its pass, which files it will use on every chunk,
/// most valuable first (`keep(_:)`): the files it writes, then the parity volumes, then the
/// files it reads in a fixed order. The first `budget - 1` of them stay open for the whole
/// pass; any other file is opened just for its one read or write. A pass reads every file
/// once per chunk in the same order, so a fixed set is the best any policy can do: rotating
/// by recency would close each file just before it is needed again and reopen every file on
/// every chunk. Without a plan, the first files asked for are kept. Engine-queue only.
final class Par1FilePool {
    /// What a run gets unless a test asks for a fixed budget: half the descriptors the
    /// process has free when the run starts, between 16 and 128.
    static func budgetForThisRun() -> Int {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return 32 }
        let soft = Int(min(limit.rlim_cur, 4096))
        var open = 0
        for fd in 0..<Int32(soft) where fcntl(fd, F_GETFD) != -1 { open += 1 }
        return min(128, max(16, (soft - open) / 2))
    }

    enum Mode {
        case read
        case write
    }

    let budget: Int
    private let stats: Par1OpenFileStats?
    private var kept: [String: FileHandle] = [:]
    /// The files the current pass keeps open, when it said (`keep(_:)`).
    private var plan: Set<String>?

    init(budget: Int, stats: Par1OpenFileStats? = nil) {
        self.budget = max(1, budget)
        self.stats = stats
        stats?.record(budget: self.budget)
    }

    deinit { closeAll() }

    private static func key(_ url: URL, _ mode: Mode) -> String {
        (mode == .read ? "r:" : "w:") + url.path
    }

    /// The files the coming pass uses on every chunk, most valuable first; the first
    /// `budget - 1` stay open. Kept files that are not among them are closed (write handles
    /// with their errors reported).
    func keep(_ files: [(url: URL, mode: Mode)]) throws {
        let chosen = Set(files.prefix(budget - 1).map { Self.key($0.url, $0.mode) })
        plan = chosen
        for (key, handle) in kept where !chosen.contains(key) {
            kept[key] = nil
            if key.hasPrefix("w:") { try handle.close() } else { try? handle.close() }
        }
    }

    /// Runs `body` with an open handle on `url`. Every caller seeks before it reads or
    /// writes: a kept handle is shared across calls, a passing one starts at offset 0.
    func withHandle<T>(_ url: URL, mode: Mode, _ body: (FileHandle) throws -> T) throws -> T {
        let key = Self.key(url, mode)
        if let handle = kept[key] { return try body(handle) }
        let handle =
            mode == .read
            ? try FileHandle(forReadingFrom: url) : try FileHandle(forWritingTo: url)
        stats?.recordOpen(url)
        if kept.count < budget - 1, plan?.contains(key) ?? true {
            kept[key] = handle
            stats?.record(openCount: kept.count)
            return try body(handle)
        }
        stats?.record(openCount: kept.count + 1)
        let result: T
        do {
            result = try body(handle)
        } catch {
            try? handle.close()
            throw error
        }
        // A write that the disk refuses late (a network volume, a quota) can surface only
        // when the file is closed: that error is the write's.
        if mode == .write { try handle.close() } else { try? handle.close() }
        return result
    }

    /// Makes everything written to `url` durable and reports any error the disk deferred:
    /// flushes and closes its kept write handle (or a fresh one), errors propagated. Nothing
    /// written is trusted before this returns.
    func finishWriting(_ url: URL) throws {
        let key = "w:" + url.path
        if let handle = kept.removeValue(forKey: key) {
            do {
                try handle.synchronize()
            } catch {
                try? handle.close()
                throw error
            }
            try handle.close()
            return
        }
        let handle = try FileHandle(forWritingTo: url)
        do {
            try handle.synchronize()
        } catch {
            try? handle.close()
            throw error
        }
        try handle.close()
    }

    /// Closes every kept handle without reporting errors: for readers, and for a run that is
    /// failing anyway. A run that keeps what it wrote calls `finishWriting` first.
    func closeAll() {
        for handle in kept.values { try? handle.close() }
        kept = [:]
        plan = nil
    }
}

/// Seams the tests use to reach the moments between a run's steps.
struct Par1TestHooks: Sendable {
    /// Create: between the hash pass and the parity pass.
    var afterHashing: (@Sendable () -> Void)?
    /// Create: each volume, after its last byte is handed to the disk and before it is
    /// finished.
    var beforeFinishingVolume: (@Sendable (URL) -> Void)?
    /// Repair: each rebuilt temporary, after its last byte is handed to the disk and before
    /// it is checked.
    var beforeCheckingRebuild: (@Sendable (URL) -> Void)?
    /// Repair: each rebuilt file's final location, after whatever occupied it moved aside and
    /// before the rebuilt file moves in.
    var beforePlacingRebuild: (@Sendable (URL) -> Void)?

    init(
        afterHashing: (@Sendable () -> Void)? = nil,
        beforeFinishingVolume: (@Sendable (URL) -> Void)? = nil,
        beforeCheckingRebuild: (@Sendable (URL) -> Void)? = nil,
        beforePlacingRebuild: (@Sendable (URL) -> Void)? = nil
    ) {
        self.afterHashing = afterHashing
        self.beforeFinishingVolume = beforeFinishingVolume
        self.beforeCheckingRebuild = beforeCheckingRebuild
        self.beforePlacingRebuild = beforePlacingRebuild
    }
}

/// MD5 and length of a file as the disk returns it, bypassing the cache where the file
/// system allows: proof that what was written is what is there.
func par1DigestOnDisk(_ url: URL) throws -> (size: UInt64, md5: MD5Digest) {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    _ = fcntl(handle.fileDescriptor, F_NOCACHE, 1)
    var hasher = Insecure.MD5()
    var size: UInt64 = 0
    while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
        hasher.update(data: chunk)
        size += UInt64(chunk.count)
    }
    return (size, MD5Digest(bytes: Data(hasher.finalize()))!)
}

/// The most files any one pool of an engine held open at once, and how many times its pools
/// opened a file (for the tests).
final class Par1OpenFileStats: @unchecked Sendable {
    private let lock = NSLock()
    private var peak = 0
    private var opens = 0
    private var opensByName: [String: Int] = [:]
    private var lastBudget = 0

    func record(openCount: Int) {
        lock.lock()
        peak = max(peak, openCount)
        lock.unlock()
    }

    func record(budget: Int) {
        lock.lock()
        lastBudget = budget
        lock.unlock()
    }

    /// The budget of the most recent run's pool.
    var budget: Int {
        lock.lock()
        defer { lock.unlock() }
        return lastBudget
    }

    func recordOpen(_ url: URL) {
        lock.lock()
        opens += 1
        opensByName[url.lastPathComponent, default: 0] += 1
        lock.unlock()
    }

    /// How many times a file with this name was opened.
    func fileOpens(named name: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return opensByName[name] ?? 0
    }

    var peakOpenFiles: Int {
        lock.lock()
        defer { lock.unlock() }
        return peak
    }

    var fileOpens: Int {
        lock.lock()
        defer { lock.unlock() }
        return opens
    }
}

/// Reads a (possibly padded) data region in fixed chunks: file bytes while they last, zeros
/// beyond — PAR1 pads every in-set file to the largest for the byte-parallel RS math. The
/// file is opened through the run's pool for each chunk rather than held open.
final class Par1ChunkReader {
    let url: URL
    private let pool: Par1FilePool
    private let dataOffset: UInt64
    private let dataSize: UInt64
    private var position: UInt64 = 0

    init(url: URL, dataOffset: UInt64, dataSize: UInt64, pool: Par1FilePool) {
        self.url = url
        self.pool = pool
        self.dataOffset = dataOffset
        self.dataSize = dataSize
    }

    /// Throws when the file cannot be opened — checked for every source before a run
    /// changes anything on disk.
    func checkReadable() throws {
        try pool.withHandle(url, mode: .read) { _ in }
    }

    /// The next `length` bytes, zero-padded past the region; `onData` sees only the file's
    /// own bytes.
    func readChunk(length: Int, onData: (Data) -> Void = { _ in }) throws -> [UInt8] {
        var chunk = [UInt8](repeating: 0, count: length)
        let remaining = position < dataSize ? dataSize - position : 0
        let toRead = Int(min(UInt64(length), remaining))
        if toRead > 0 {
            // dataOffset + position stays inside the file: callers bound the region by the
            // file's real size before a reader is made.
            let offset = dataOffset + position
            let data = try pool.withHandle(url, mode: .read) { handle -> Data? in
                try handle.seek(toOffset: offset)
                return try handle.read(upToCount: toRead)
            }
            guard let data, data.count == toRead else {
                throw EngineError.engine(
                    code: 4, message: "a file ended sooner than the set says it should")
            }
            chunk.replaceSubrange(0..<toRead, with: data)
            onData(data)
        }
        position += UInt64(length)
        return chunk
    }
}

/// Picks the names a repair moves files to inside one folder — `name.1` for a damaged file
/// moved aside, `name.restored` for a rebuilt copy kept beside it — so that every one fits
/// the folder's file-name limit and none is taken twice. A name too long for a suffix keeps
/// as much of its start as fits, cut between characters.
struct Par1NamePlanner {
    let folder: URL
    /// The longest file name the folder's volume accepts, in UTF-8 bytes.
    let nameMax: Int
    private var reserved: Set<String>

    init(folder: URL, reserving names: [String]) {
        self.folder = folder
        let limit = pathconf(folder.path, _PC_NAME_MAX)
        self.nameMax = limit > 0 ? limit : 255
        self.reserved = Set(names.map(Self.key))
    }

    /// True when `name` can be a file name in this folder at all.
    func fits(_ name: String) -> Bool { name.utf8.count <= nameMax }

    /// A free `name.1`, `name.2`, … (for a damaged file moved aside).
    mutating func backupName(for name: String) -> String {
        free(name) { ".\($0)" }
    }

    /// A free `name.restored`, `name.restored2`, … (for a rebuilt copy kept beside it).
    mutating func keptName(for name: String) -> String {
        free(name) { $0 == 1 ? ".restored" : ".restored\($0)" }
    }

    private mutating func free(_ name: String, suffix: (Int) -> String) -> String {
        var counter = 1
        while true {
            let tail = suffix(counter)
            var stem = name
            while !stem.isEmpty, stem.utf8.count + tail.utf8.count > nameMax { stem.removeLast() }
            let candidate = stem + tail
            let path = folder.appendingPathComponent(candidate).path
            if !reserved.contains(Self.key(candidate)),
                (try? FileManager.default.attributesOfItem(atPath: path)) == nil
            {
                reserved.insert(Self.key(candidate))
                return candidate
            }
            counter += 1
        }
    }

    /// The loosest rule, whatever the volume: a planned name never even resembles another.
    private static func key(_ name: String) -> String {
        Par1FolderNames.looseKey(name)
    }
}

/// The hidden files a repair rebuilds into (`.modernpar-recover-XXXXXXXX`). A repair that is
/// stopped by a crash or a forced quit leaves its full-size temporaries behind, so every run
/// first sweeps its set's folder of stale ones — never one that a run in this process is
/// still writing, and never one touched in the last hour (it may belong to another process).
enum Par1RecoveryTemps {
    static let prefix = ".modernpar-recover-"
    /// How long a temporary must have been left alone before a sweep removes it.
    static let staleAfter: TimeInterval = 3600

    /// Paths of the temporaries this process's runs are writing or keeping right now.
    private static let live = OSAllocatedUnfairLock(initialState: Set<String>())

    /// A new temporary's location beside `finalURL`, registered as live.
    static func make(beside finalURL: URL) -> URL {
        let url = finalURL.deletingLastPathComponent()
            .appendingPathComponent(prefix + String(UUID().uuidString.prefix(8)))
        _ = live.withLock { $0.insert(key(url)) }
        return url
    }

    /// One spelling per location: the folder's links resolved (`/var` and `/private/var`
    /// name one folder).
    private static func key(_ url: URL) -> String {
        url.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(url.lastPathComponent).path
    }

    /// The temporary is gone, placed or handed over: a later sweep may treat its name as
    /// any other.
    static func release(_ url: URL) {
        _ = live.withLock { $0.remove(key(url)) }
    }

    static func isLive(_ url: URL) -> Bool {
        live.withLock { $0.contains(key(url)) }
    }

    /// Removes the stale temporaries in `folder`; returns how many it removed.
    @discardableResult
    static func sweep(_ folder: URL, now: Date = Date()) -> Int {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: folder.path) else { return 0 }
        var removed = 0
        for name in names where name.hasPrefix(prefix) && name.count == prefix.count + 8 {
            let url = folder.appendingPathComponent(name)
            guard !isLive(url),
                let attributes = try? manager.attributesOfItem(atPath: url.path),
                attributes[.type] as? FileAttributeType == .typeRegular,
                let modified = attributes[.modificationDate] as? Date
            else { continue }
            let created = attributes[.creationDate] as? Date ?? modified
            guard now.timeIntervalSince(max(modified, created)) > staleAfter else { continue }
            if (try? manager.removeItem(at: url)) != nil { removed += 1 }
        }
        return removed
    }
}
