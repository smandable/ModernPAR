import Foundation
import ModernPARCore
import Observation
import Testing

@testable import ArchiveKit

/// Cancel versus the move into place, through a real session and a real extractor: the
/// extractor is held at its point of no return and the window's Cancel lands on one side of
/// it. Before: nothing is placed and the window reads cancelled. After: the output is placed
/// and the run ends as if Cancel had not been pressed. Never both.
@MainActor
struct ExtractCancelRaceTests {

    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures")

    /// Blocks the extractor's thread at one moment of the commit until released.
    final class Hold: @unchecked Sendable {
        let moment: ExtractCommitGate.Moment
        private let reached: AsyncStream<Void>
        private let reachedContinuation: AsyncStream<Void>.Continuation
        private let gate = DispatchSemaphore(value: 0)

        init(at moment: ExtractCommitGate.Moment) {
            self.moment = moment
            (reached, reachedContinuation) = AsyncStream.makeStream()
        }

        func callAsFunction(_ moment: ExtractCommitGate.Moment) {
            guard moment == self.moment else { return }
            reachedContinuation.yield()
            gate.wait()
        }

        func waitUntilReached() async {
            var iterator = reached.makeAsyncIterator()
            _ = await iterator.next()
        }

        func release() { gate.signal() }
    }

    /// Forwards a real extractor's events, and keeps draining it after the session drops the
    /// stream, so the run only stops through the shared gate — and the test can wait for the
    /// extractor to be completely done.
    struct Drained: ArchiveExtractor {
        let inner: any ArchiveExtractor
        let finished: AsyncStream<Void>.Continuation

        func extract(
            _ archive: SessionRoute, options: ExtractOptions, password: any PasswordProvider,
            conflicts: any ConflictResolver
        ) -> AsyncStream<EngineEvent> {
            let events = inner.extract(
                archive, options: options, password: password, conflicts: conflicts)
            let finished = finished
            return AsyncStream { continuation in
                Task {
                    for await event in events { continuation.yield(event) }
                    continuation.finish()
                    finished.yield()
                }
            }
        }
    }

    final class Once: @unchecked Sendable {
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

    /// Waits for a session state through observation (no polling, no clock).
    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async {
        while !condition() {
            await withCheckedContinuation { continuation in
                let once = Once(continuation)
                let met = withObservationTracking {
                    condition()
                } onChange: {
                    once.resume()
                }
                if met { once.resume() }
            }
        }
    }

    private static let lateLine =
        "Too late to cancel: the extracted files were already being moved into place."

    private func race(
        _ extractor: any ArchiveExtractor, fixture: String,
        cancelAt moment: ExtractCommitGate.Moment
    ) async throws -> (session: OperationSession, folder: URL, endedBefore: Int) {
        let source = Self.fixtures.appendingPathComponent(fixture)
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("race-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let archive = folder.appendingPathComponent(source.lastPathComponent)
        try FileManager.default.copyItem(at: source, to: archive)
        let route = SessionRoute(
            mode: .extractArchive,
            folderBookmark: try? ScopedAccess.bookmark(for: folder),
            anchorBookmark: try ScopedAccess.bookmark(for: archive))

        let hold = Hold(at: moment)
        var options = ExtractOptions()
        options.commitGate = ExtractCommitGate { hold($0) }
        let (finished, finishedContinuation) = AsyncStream<Void>.makeStream()
        let session = OperationSession()
        let endedBefore = session.runEnded
        session.startExtract(
            route, using: Drained(inner: extractor, finished: finishedContinuation),
            options: options, password: CountingPasswordProvider(nil),
            conflicts: AutoConflictResolver(.cancel))

        await hold.waitUntilReached()
        // Everything unpacked before the hold has reached the window: every row reads extracted.
        await waitUntil { !session.rows.isEmpty && session.rows.allSatisfy { $0.status == .ok } }
        session.cancel()
        hold.release()
        // The extractor is completely done (staging cleaned up, output placed or not) …
        var iterator = finished.makeAsyncIterator()
        _ = await iterator.next()
        // … and the session has applied whatever it still receives.
        await waitUntil { !session.isBusy }
        return (session, folder, endedBefore)
    }

    private func contents(of folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    @Test(arguments: [("zip/plain.zip", "zip"), ("rar/rar3-subdirs.rar", "rar")])
    func aCancelBeforeThePointOfNoReturnPlacesNothing(fixture: String, kind: String)
        async throws
    {
        let extractor: any ArchiveExtractor = kind == "zip" ? ZipExtractor() : RARExtractor()
        let (session, folder, endedBefore) = try await race(
            extractor, fixture: fixture, cancelAt: .aboutToCommit)
        defer { try? FileManager.default.removeItem(at: folder) }
        let archiveName = (fixture as NSString).lastPathComponent
        #expect(try contents(of: folder) == [archiveName], "nothing reached the folder")
        #expect(session.docStatus == .cancelled)
        #expect(!session.rows.isEmpty)
        #expect(session.rows.allSatisfy { $0.status == .pending })
        #expect(session.placedURL == nil)
        #expect(session.runEnded == endedBefore + 1)
        #expect(session.lastRunEnd?.wasCancelled == true)
        #expect(session.log.last == "Nothing was extracted.")
        #expect(!session.log.contains(Self.lateLine))
    }

    @Test(arguments: [("zip/plain.zip", "zip"), ("rar/rar3-subdirs.rar", "rar")])
    func aCancelPastThePointOfNoReturnLetsTheRunFinish(fixture: String, kind: String)
        async throws
    {
        let extractor: any ArchiveExtractor = kind == "zip" ? ZipExtractor() : RARExtractor()
        let (session, folder, endedBefore) = try await race(
            extractor, fixture: fixture, cancelAt: .committed)
        defer { try? FileManager.default.removeItem(at: folder) }
        let archiveName = (fixture as NSString).lastPathComponent
        let placed = try #require(session.placedURL)
        #expect(FileManager.default.fileExists(atPath: placed.path))
        #expect(try contents(of: folder).count == 2, "the archive and its placed output")
        #expect(try contents(of: folder).contains(archiveName))
        #expect(session.docStatus == .extractedSuccessfully)
        #expect(!session.rows.isEmpty)
        #expect(session.rows.allSatisfy { $0.status == .ok })
        #expect(session.runEnded == endedBefore + 1, "the run ends exactly once")
        #expect(session.lastRunEnd?.wasCancelled == false)
        #expect(session.lastRunEnd?.status == .extractedSuccessfully)
        #expect(session.log.filter { $0 == Self.lateLine }.count == 1)
        #expect(!session.log.contains("Nothing was extracted."))
    }
}
