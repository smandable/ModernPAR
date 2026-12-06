import Foundation

/// The security scopes a window started to open its route (a folder's grant, a set's file),
/// held for as long as the window is on screen and given back when it goes away. A sandboxed
/// app that leaks scopes eventually cannot add new locations until it relaunches, and one
/// folder-open can start a window — a scope — per set found. (v1.3)
@MainActor
public final class WindowScopes {
    private var held: [URL] = []
    private let stop: (URL) -> Void

    public init(stop: @escaping (URL) -> Void = { $0.stopAccessingSecurityScopedResource() }) {
        self.stop = stop
    }

    /// How many scopes are held.
    public var count: Int { held.count }

    /// Keeps a scope `ScopedAccess.resolve` reported as started; one it did not start is not
    /// this window's to stop.
    public func hold(_ url: URL, didStart: Bool) {
        if didStart { held.append(url) }
    }

    /// Stops every held scope now.
    public func releaseAll() {
        let urls = held
        held = []
        for url in urls { stop(url) }
    }

    /// Stops every held scope once `session` has no run in flight: a Cancel takes effect at
    /// once for most runs, but an extraction already moving its output into place finishes
    /// first. Waits through observation, never a clock.
    public func release(after session: OperationSession) async {
        while session.isBusy {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let once = ResumeOnce(continuation)
                let idle = withObservationTracking {
                    !session.isBusy
                } onChange: {
                    once.resume()
                }
                if idle { once.resume() }
            }
        }
        releaseAll()
    }
}

/// Resumes a continuation at most once, from whichever thread gets there first.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }
    func resume() {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume()
    }
}
