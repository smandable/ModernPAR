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

    // MARK: After a declined folder grant

    /// Records the route of each run it is asked for, and stays silent.
    final class RecordingEngine: PAR2Engine, @unchecked Sendable {
        var routes: [SessionRoute] = []
        func run(_ route: SessionRoute) -> AsyncStream<EngineEvent> {
            routes.append(route)
            return AsyncStream { _ in }
        }
    }

    /// A copy of the fixture set opened (parse only) in a folder the test process can then
    /// no longer read, so a verify needs the folder grant. Callers must `restore` the folder.
    private func setNeedingAGrant() async throws -> (session: OperationSession, folder: URL) {
        let source = OpenSessionTests.fixtures.appendingPathComponent("par2cmdline")
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("declined-verify-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.copyItem(at: source, to: folder)
        let session = OperationSession()
        session.open(folder.appendingPathComponent("set.par2"))
        await session.task?.value
        try #require(session.anchorURL != nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o300], ofItemAtPath: folder.path)
        try #require(session.needsFolderGrant)
        return (session, folder)
    }

    private func restore(_ folder: URL) {
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try? FileManager.default.removeItem(at: folder)
    }

    /// Verify Only, grant panel cancelled, then Grant Folder Access…: the run that follows is
    /// still Verify Only — no repair, and a green end arms no post-processing.
    @Test func aDeclinedVerifyOnlyComesBackAsVerifyOnly() async throws {
        let (session, folder) = try await setNeedingAGrant()
        defer { restore(folder) }
        defer { session.cancel() }
        let engine = RecordingEngine()
        session.requestVerify(using: engine, autoRepair: false, verifyOnly: true)
        #expect(session.awaitingFolderGrant)
        session.folderGrantDeclined()
        #expect(session.docStatus == .folderAccessNeeded)

        // Access is given (here: the folder becomes readable) and the banner asks again,
        // with automatic repair on in Settings.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        session.requestDeclinedVerify(using: engine, autoRepair: true)
        #expect(engine.routes.count == 1)
        #expect(engine.routes.first?.autoRepair == false)
        session.apply([
            .docStatusChanged(.allFilesOK), .finished(.success(OperationSummary())),
        ])
        #expect(session.postProcessReady == 0)
        #expect(session.lastRunEnd?.triggersPostProcess == false)
    }

    /// The set-aside verify belongs to the decline: once a run has started, the banner's
    /// fallback (the Settings choice) applies again.
    @Test func theSetAsideVerifyIsUsedOnce() async throws {
        let (session, folder) = try await setNeedingAGrant()
        defer { restore(folder) }
        defer { session.cancel() }
        let engine = RecordingEngine()
        session.requestVerify(using: engine, autoRepair: false, verifyOnly: true)
        session.folderGrantDeclined()
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        session.requestDeclinedVerify(using: engine, autoRepair: true)
        session.apply([.docStatusChanged(.allFilesOK), .finished(.success(OperationSummary()))])
        session.requestDeclinedVerify(using: engine, autoRepair: true)
        #expect(engine.routes.count == 2)
        #expect(engine.routes.last?.autoRepair == true)
    }
}
