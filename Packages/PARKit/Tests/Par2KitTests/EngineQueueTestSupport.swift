import Foundation

@testable import Par2Kit

// No test blocks a Swift concurrency thread waiting for the engine. The engine runs one
// operation per process at a time, so a call can wait minutes behind other suites' engine
// work; parked on the cooperative pool (three threads on a three-core CI runner), such waits
// can use up the pool while the run holding the engine waits for work that needs it.

/// Runs `body` (a direct shim call) on the engine's serial queue, as EmbeddedEngine's runs
/// do, and resumes the caller with its result.
func runOnEngineQueue<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        EngineRunSupport.serialQueue.async { continuation.resume(returning: body()) }
    }
}

/// Waits for `semaphore` on a thread of its own rather than the caller's.
func waitOffThePool(
    _ semaphore: DispatchSemaphore, timeout: DispatchTime
) async -> DispatchTimeoutResult {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
            continuation.resume(returning: semaphore.wait(timeout: timeout))
        }
    }
}

/// Waits for `group` on a thread of its own rather than the caller's.
func waitOffThePool(_ group: DispatchGroup, timeout: DispatchTime) async -> DispatchTimeoutResult {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
            continuation.resume(returning: group.wait(timeout: timeout))
        }
    }
}
