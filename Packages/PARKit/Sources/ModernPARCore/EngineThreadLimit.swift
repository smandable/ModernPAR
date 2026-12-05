import Foundation

/// The "Limit PAR2 processing to N CPU cores" preference as the PAR2 engines read it: a
/// thread count (0 = all cores, turbo's default) that `Settings` publishes on the main actor
/// and each engine run reads when it STARTS, on whatever thread starts it. The engines are
/// built once at launch, so a change applies to the next verify, repair or create without
/// rebuilding them. (doc-01 §5.6; turbo's `-t<n>`)
public final class EngineThreadLimit: @unchecked Sendable {
    private let lock = NSLock()
    private var count: UInt32

    /// `threadCount` 0 = no limit.
    public init(threadCount: UInt32 = 0) {
        count = threadCount
    }

    /// The thread count the next engine run passes to turbo; 0 = all cores.
    public var threadCount: UInt32 {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    public func set(threadCount: UInt32) {
        lock.lock()
        count = threadCount
        lock.unlock()
    }
}
