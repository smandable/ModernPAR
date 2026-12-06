import Foundation
import Testing

@testable import ModernPARCore

/// Operation ▸ Verify Only is the check with no side effects: a green end does not arm the
/// post-process chain, which would extract the set and could move its volumes to the Trash.
@MainActor
struct VerifyOnlyTests {
    typealias SilentEngine = RunFailureStatusTests.SilentEngine

    private func greenEnd(verifyOnly: Bool) -> OperationSession {
        let session = OperationSession()
        session.start(
            SessionRoute(mode: .verifyRepair, autoRepair: false), engine: SilentEngine(),
            verifyOnly: verifyOnly)
        session.apply([
            .docStatusChanged(.checking),
            .docStatusChanged(.allFilesOK),
            .finished(.success(OperationSummary())),
        ])
        return session
    }

    @Test func aGreenVerifyOnlyDoesNotArmPostProcessing() {
        let session = greenEnd(verifyOnly: true)
        defer { session.cancel() }
        #expect(session.docStatus == .allFilesOK)
        #expect(session.postProcessReady == 0)
        #expect(session.lastRunEnd?.triggersPostProcess == false)
        // Its run end still settles the window's pipeline (queue, notices).
        #expect(session.runEnded == 1)
    }

    /// A Verify that is not Verify Only — the toolbar's, with automatic repair off — still
    /// runs the user's pipeline.
    @Test func anOrdinaryGreenVerifyStillArmsPostProcessing() {
        let session = greenEnd(verifyOnly: false)
        defer { session.cancel() }
        #expect(session.postProcessReady == 1)
        #expect(session.lastRunEnd?.triggersPostProcess == true)
    }

    /// The next ordinary verify in the same window arms the chain again.
    @Test func verifyOnlyBelongsToItsOwnRun() {
        let session = greenEnd(verifyOnly: true)
        defer { session.cancel() }
        session.start(SessionRoute(mode: .verifyRepair), engine: SilentEngine())
        session.apply([
            .docStatusChanged(.allFilesOK), .finished(.success(OperationSummary())),
        ])
        #expect(session.postProcessReady == 1)
    }

    /// A green Verify Only posts its own verify notice: no post-processing decision follows.
    @Test func aGreenVerifyOnlyPostsItsNoticeAtOnce() {
        let session = greenEnd(verifyOnly: true)
        defer { session.cancel() }
        var notices = CompletionNotices()
        let notice = notices.runEnded(
            session.lastRunEnd,
            context: CompletionNoticeContext(
                documentName: "set.par2", revealURL: nil, unattended: false))
        #expect(notice?.outcome == .allFilesOK)
    }
}
