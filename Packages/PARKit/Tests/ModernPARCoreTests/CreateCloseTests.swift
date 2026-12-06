import Foundation
import Testing

@testable import ModernPARCore

/// The session half of closing a New PAR Set window: the window's close calls `cancel()`,
/// which ends the create engine's stream and the run, so no notice, no Finder reveal and no
/// busy session are left behind. That the window calls it at all is tested with a window on
/// screen (`SetWindowOpenTests.closingACreateWindowCancelsItsCreate`).
@MainActor
struct CreateCloseTests {

    /// A creator that runs until its stream is ended, and says when that happened.
    final class OpenEndedCreator: Par2Creator, @unchecked Sendable {
        private let ended: AsyncStream<Void>.Continuation
        let endings: AsyncStream<Void>

        init() {
            (endings, ended) = AsyncStream.makeStream(of: Void.self)
        }

        func create(_ request: CreateRequest) -> AsyncStream<EngineEvent> {
            let ended = ended
            return AsyncStream { continuation in
                continuation.onTermination = { _ in ended.yield() }
            }
        }
    }

    @Test func cancellingAWindowsCreateEndsTheEngineAndTheRun() async {
        let creator = OpenEndedCreator()
        let session = OperationSession()
        session.startCreate(
            CreateRequest(
                parFile: FileManager.default.temporaryDirectory.appendingPathComponent(
                    "never-written-\(UUID().uuidString).par2"),
                files: [], options: CreateOptions()),
            using: creator)
        session.apply([.docStatusChanged(.creating), .overallProgress(fraction: 0.3)])
        #expect(session.isBusy)

        session.cancel()

        #expect(!session.isBusy)
        #expect(session.docStatus == .cancelled)
        #expect(session.lastRunEnd?.kind == .create)
        #expect(session.lastRunEnd?.wasCancelled == true)
        var notices = CompletionNotices()
        #expect(
            notices.runEnded(
                session.lastRunEnd,
                context: CompletionNoticeContext(
                    documentName: "new.par2", revealURL: nil, unattended: false)) == nil)
        // The engine's stream was ended, which is what stops a running create.
        var iterator = creator.endings.makeAsyncIterator()
        #expect(await iterator.next() != nil)
    }
}
