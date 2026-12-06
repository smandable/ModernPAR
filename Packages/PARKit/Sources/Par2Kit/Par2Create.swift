import Foundation
import Par2Cxx

/// Thin Swift face over `par2shim_create`, for tests that need a PAR2 set on disk. The app
/// creates sets through `EmbeddedEngine.create`, which adds the window's options, progress and
/// cancellation; nothing in the app calls this.
///
/// The engine runs one operation per process at a time (Par2Shim's mutex), so a create can
/// wait for another run to finish. It waits on the engine's own serial queue and the caller
/// is resumed when it is done: an async caller never parks a Swift concurrency thread on the
/// engine. Blocking those threads instead can use up the cooperative pool (three threads on a
/// three-core CI runner) while the run holding the mutex waits for work that needs that pool.
public enum Par2Create {
    public struct Failure: Error, Equatable {
        public let code: Int32
    }

    /// Creates `parFile` covering `files` (all in one folder). `recoveryBlockCount` is the
    /// explicit block count — derive it from a redundancy percentage with `RecoveryMath`.
    /// Files are passed through unfiltered: a 0-byte file becomes a member with no slices (see
    /// par2shim.h). The app's create path (`EmbeddedEngine.create`) skips them like the par2
    /// CLI.
    public static func createSet(
        parFile: URL,
        files: [URL],
        blockSize: UInt64,
        recoveryBlockCount: UInt32,
        threads: UInt32 = 0
    ) async throws {
        let result = await withCheckedContinuation {
            (continuation: CheckedContinuation<Int32, Never>) in
            EngineRunSupport.serialQueue.async {
                continuation.resume(
                    returning: runShim(
                        parFile: parFile, files: files, blockSize: blockSize,
                        recoveryBlockCount: recoveryBlockCount, threads: threads))
            }
        }
        guard result == Int32(PAR2SHIM_SUCCESS.rawValue) else {
            throw Failure(code: result)
        }
    }

    private static func runShim(
        parFile: URL, files: [URL], blockSize: UInt64, recoveryBlockCount: UInt32, threads: UInt32
    ) -> Int32 {
        var argv: [UnsafePointer<CChar>?] = files.map { UnsafePointer(strdup($0.path)) }
        defer {
            for pointer in argv { free(UnsafeMutablePointer(mutating: pointer)) }
        }
        let result = argv.withUnsafeBufferPointer { buffer in
            par2shim_create(
                parFile.path,
                nil,
                buffer.baseAddress,
                files.count,
                blockSize,
                recoveryBlockCount,
                PAR2SHIM_SCHEME_VARIABLE,
                0,
                threads,
                0,
                nil, nil, nil, nil)
        }
        return Int32(result.rawValue)
    }
}
