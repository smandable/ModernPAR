import Foundation

/// Bounds how many files one PAR1 run holds open at once. A set may protect 255 files and
/// carry 99 volumes, and every one of them is read (or written) on each pass over the data;
/// a Mac app starts with a soft limit of 256 descriptors and already holds dozens. The pool
/// keeps the first `budget - 1` files it is asked for open for the whole run and opens any
/// further file just for the one read or write, so a run never holds more than `budget`.
/// Engine-queue only.
final class Par1FilePool {
    /// What the engines use unless a test asks for less.
    static let defaultBudget = 32

    enum Mode {
        case read
        case write
    }

    private let budget: Int
    private let stats: Par1OpenFileStats?
    private var kept: [String: FileHandle] = [:]

    init(budget: Int = Par1FilePool.defaultBudget, stats: Par1OpenFileStats? = nil) {
        self.budget = max(1, budget)
        self.stats = stats
    }

    deinit { closeAll() }

    /// Runs `body` with an open handle on `url`. Every caller seeks before it reads or
    /// writes: a kept handle is shared across calls, a passing one starts at offset 0.
    func withHandle<T>(_ url: URL, mode: Mode, _ body: (FileHandle) throws -> T) throws -> T {
        let key = (mode == .read ? "r:" : "w:") + url.path
        if let handle = kept[key] { return try body(handle) }
        let handle =
            mode == .read
            ? try FileHandle(forReadingFrom: url) : try FileHandle(forWritingTo: url)
        if kept.count < budget - 1 {
            kept[key] = handle
            stats?.record(openCount: kept.count)
            return try body(handle)
        }
        stats?.record(openCount: kept.count + 1)
        defer { try? handle.close() }
        return try body(handle)
    }

    /// Closes every kept handle (before files are moved, and at the end of a run).
    func closeAll() {
        for handle in kept.values { try? handle.close() }
        kept = [:]
    }
}

/// The most files any one pool of an engine held open at once (for the tests).
final class Par1OpenFileStats: @unchecked Sendable {
    private let lock = NSLock()
    private var peak = 0

    func record(openCount: Int) {
        lock.lock()
        peak = max(peak, openCount)
        lock.unlock()
    }

    var peakOpenFiles: Int {
        lock.lock()
        defer { lock.unlock() }
        return peak
    }
}

/// Reads a (possibly padded) data region in fixed chunks: file bytes while they last, zeros
/// beyond — PAR1 pads every in-set file to the largest for the byte-parallel RS math. The
/// file is opened through the run's pool for each chunk rather than held open.
final class Par1ChunkReader {
    private let url: URL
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
