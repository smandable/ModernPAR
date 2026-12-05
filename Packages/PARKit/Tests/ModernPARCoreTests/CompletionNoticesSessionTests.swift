import Foundation
import Testing

@testable import ModernPARCore

/// `OperationSession` records how each run ended (`lastRunEnd`), and the completion-notice
/// tracker, fed the way the set and create windows feed it, posts exactly one notice per
/// pipeline.
@MainActor
struct CompletionNoticesSessionTests {

    /// Emits canned events, then finishes.
    struct ScriptedEngine: PAR2Engine, Par2Creator {
        let events: [EngineEvent]
        func run(_ route: SessionRoute) -> AsyncStream<EngineEvent> { stream() }
        func create(_ request: CreateRequest) -> AsyncStream<EngineEvent> { stream() }
        private func stream() -> AsyncStream<EngineEvent> {
            AsyncStream { continuation in
                for event in events { continuation.yield(event) }
                continuation.finish()
            }
        }
    }

    /// Starts, then never finishes until cancelled.
    struct HangingEngine: PAR2Engine {
        func run(_ route: SessionRoute) -> AsyncStream<EngineEvent> {
            AsyncStream { continuation in
                continuation.yield(.docStatusChanged(.checking))
            }
        }
    }

    struct FakeExtractor: ArchiveExtractor {
        let events: [EngineEvent]
        func extract(
            _ archive: SessionRoute, options: ExtractOptions, password: any PasswordProvider,
            conflicts: any ConflictResolver
        ) -> AsyncStream<EngineEvent> {
            AsyncStream { continuation in
                for event in events { continuation.yield(event) }
                continuation.finish()
            }
        }
    }

    struct NoPassword: PasswordProvider {
        func password(forVolume name: String) async -> String? { nil }
    }

    struct KeepBoth: ConflictResolver {
        func resolve(conflictAt url: URL) async -> ConflictPolicy { .keepBoth }
    }

    static let fixtures = Bundle.module.url(forResource: "Fixtures", withExtension: nil)!

    private func drain(_ session: OperationSession) async {
        for _ in 0..<400 {
            if !session.isBusy { return }
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func verify(ending status: DocStatus, result: Result<OperationSummary, EngineError>)
        -> ScriptedEngine
    {
        ScriptedEngine(events: [
            .docStatusChanged(.checking), .docStatusChanged(status), .finished(result),
        ])
    }

    private let context = CompletionNoticeContext(
        documentName: "set.par2", revealURL: URL(fileURLWithPath: "/tmp/set.par2"),
        unattended: false)

    @Test func aGreenVerifyIsRecordedAsThePostProcessTrigger() async {
        let session = OperationSession()
        session.start(
            SessionRoute(mode: .verifyRepair),
            engine: verify(ending: .restoredSuccessfully, result: .success(OperationSummary())))
        await drain(session)
        let end = session.lastRunEnd
        #expect(end?.kind == .verifyRepair)
        #expect(end?.status == .restoredSuccessfully)
        #expect(end?.triggersPostProcess == true)
        #expect(end?.wasCancelled == false)
        #expect(session.postProcessReady == 1)

        // The window: run end first (nothing yet), then the post-process decision posts.
        var notices = CompletionNotices()
        #expect(notices.runEnded(end, context: context) == nil)
        let posted = notices.postProcessResolved(
            end, chainedIntoExtraction: false, context: context)
        #expect(posted?.outcome == .repaired)
    }

    @Test func aRedVerifyPostsAtTheRunEndWithTheBlocksFigure() async {
        let session = OperationSession()
        session.start(
            SessionRoute(mode: .verifyRepair),
            engine: verify(
                ending: .needMoreRecovery(blocks: 3),
                result: .success(OperationSummary(repaired: 0, stillMissing: 1))))
        await drain(session)
        #expect(session.lastRunEnd?.triggersPostProcess == false)
        #expect(session.postProcessReady == 0)
        var notices = CompletionNotices()
        let posted = notices.runEnded(session.lastRunEnd, context: context)
        #expect(posted?.body == "“set.par2” needs 3 more recovery blocks.")
    }

    @Test func eachRunGetsANewSequence() async {
        let session = OperationSession()
        let engine = verify(ending: .allFilesOK, result: .success(OperationSummary()))
        session.start(SessionRoute(mode: .verifyRepair), engine: engine)
        await drain(session)
        let first = session.lastRunEnd?.sequence
        session.start(SessionRoute(mode: .verifyRepair), engine: engine)
        await drain(session)
        #expect(first != nil)
        #expect(session.lastRunEnd?.sequence != first)
    }

    @Test func aParseOnlyOpenRecordsNoRunEnd() async throws {
        let session = OperationSession()
        let before = session.runEnded
        session.open(Self.fixtures.appendingPathComponent("par2cmdline/set.par2"))
        for _ in 0..<200 where session.runEnded == before {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(session.runEnded > before)
        #expect(session.lastRunEnd == nil)
        var notices = CompletionNotices()
        #expect(notices.runEnded(session.lastRunEnd, context: context) == nil)
    }

    @Test func cancellingABusyRunIsRecordedAsCancelledAndPostsNothing() async throws {
        let session = OperationSession()
        session.start(SessionRoute(mode: .verifyRepair), engine: HangingEngine())
        for _ in 0..<200 where session.docStatus != .checking {
            try await Task.sleep(for: .milliseconds(5))
        }
        session.cancel()
        #expect(session.lastRunEnd?.wasCancelled == true)
        #expect(session.lastRunEnd?.status == .cancelled)
        var notices = CompletionNotices()
        #expect(notices.runEnded(session.lastRunEnd, context: context) == nil)
    }

    @Test func anEngineReportedCancelIsRecordedAsCancelled() async {
        let session = OperationSession()
        session.start(
            SessionRoute(mode: .verifyRepair),
            engine: ScriptedEngine(events: [
                .docStatusChanged(.checking), .finished(.failure(.cancelled)),
            ]))
        await drain(session)
        #expect(session.lastRunEnd?.wasCancelled == true)
    }

    @Test func aCreateIsRecordedAndPostsOnce() async {
        let session = OperationSession()
        let parFile = URL(fileURLWithPath: "/tmp/new.par2")
        session.startCreate(
            CreateRequest(
                parFile: parFile, files: [URL(fileURLWithPath: "/tmp/a.bin")],
                options: CreateOptions()),
            using: ScriptedEngine(events: [
                .docStatusChanged(.creating), .extractionPlaced(parFile),
                .docStatusChanged(.createdSuccessfully), .finished(.success(OperationSummary())),
            ]))
        await drain(session)
        #expect(session.lastRunEnd?.kind == .create)
        var notices = CompletionNotices()
        let createContext = CompletionNoticeContext(
            documentName: parFile.lastPathComponent, revealURL: session.placedURL,
            unattended: false)
        let posted = notices.runEnded(session.lastRunEnd, context: createContext)
        #expect(posted?.outcome == .created)
        #expect(posted?.revealURL == parFile)
        // A later runEnded bump with no new run reposts nothing.
        #expect(notices.runEnded(session.lastRunEnd, context: createContext) == nil)
    }

    @Test func aVerifyThatChainsIntoExtractionPostsOnlyTheExtractionsOutcome() async {
        let session = OperationSession()
        var notices = CompletionNotices()
        session.start(
            SessionRoute(mode: .verifyRepair),
            engine: verify(ending: .allFilesOK, result: .success(OperationSummary())))
        await drain(session)
        // SwiftUI may hand the window the post-process trigger before the run end.
        #expect(
            notices.postProcessResolved(
                session.lastRunEnd, chainedIntoExtraction: true, context: context) == nil)
        #expect(notices.runEnded(session.lastRunEnd, context: context) == nil)

        // A wrong password: re-prompted and retried, not the end.
        session.chainIntoArchive(
            URL(fileURLWithPath: "/tmp/payload.rar"), ruleName: "Built-in Unrar",
            using: FakeExtractor(events: [
                .docStatusChanged(.extracting), .finished(.failure(.badPassword)),
            ]),
            password: NoPassword(), conflicts: KeepBoth())
        await drain(session)
        #expect(session.lastRunEnd?.kind == .extract)
        #expect(session.lastRunEnd?.willRetry == true)
        #expect(notices.runEnded(session.lastRunEnd, context: context) == nil)

        // The retry fails for good: one "Extraction failed" for the whole pipeline.
        session.startExtract(
            SessionRoute(mode: .extractArchive),
            using: FakeExtractor(events: [
                .docStatusChanged(.extracting), .docStatusChanged(.extractionFailed),
                .finished(.failure(.engine(code: 12, message: "damaged"))),
            ]),
            password: NoPassword(), conflicts: KeepBoth(), preservingHistory: true)
        await drain(session)
        #expect(session.lastRunEnd?.wasCancelled == false)
        let failed = notices.runEnded(
            session.lastRunEnd,
            context: CompletionNoticeContext(
                documentName: "payload.rar", revealURL: nil, unattended: false))
        #expect(failed?.title == "Extraction failed")
    }

    @Test func decliningThePasswordPromptOfAChainedExtractionPostsNothing() async {
        let session = OperationSession()
        var notices = CompletionNotices()
        session.start(
            SessionRoute(mode: .verifyRepair),
            engine: verify(ending: .allFilesOK, result: .success(OperationSummary())))
        await drain(session)
        _ = notices.postProcessResolved(
            session.lastRunEnd, chainedIntoExtraction: true, context: context)
        // Wrong password first, then Cancel at the re-prompt.
        session.chainIntoArchive(
            URL(fileURLWithPath: "/tmp/payload.rar"), ruleName: "Built-in Unrar",
            using: FakeExtractor(events: [
                .docStatusChanged(.extracting), .finished(.failure(.badPassword)),
            ]),
            password: NoPassword(), conflicts: KeepBoth())
        await drain(session)
        #expect(notices.runEnded(session.lastRunEnd, context: context) == nil)
        #expect(!session.passwordPromptDeclined)
        session.startExtract(
            SessionRoute(mode: .extractArchive),
            using: FakeExtractor(events: [
                .docStatusChanged(.extracting), .finished(.failure(.passwordNeeded)),
            ]),
            password: NoPassword(), conflicts: KeepBoth(), preservingHistory: true)
        await drain(session)
        #expect(session.docStatus == .extractionFailed)
        #expect(session.lastRunEnd?.wasCancelled == true)
        #expect(session.passwordPromptDeclined)
        #expect(notices.runEnded(session.lastRunEnd, context: context) == nil)
        #expect(!notices.awaitingChainedExtraction)
    }

    @Test func aSetOpenedIntoAWindowThatExtractedListsAsASet() async throws {
        // A window that ran an extraction, then has a .par2 opened into it with no verify
        // started (grant pending or declined, a read-only set): the list is the set's.
        let session = OperationSession()
        session.startExtract(
            SessionRoute(mode: .extractArchive),
            using: FakeExtractor(events: [
                .docStatusChanged(.extracting), .finished(.success(OperationSummary())),
            ]),
            password: NoPassword(), conflicts: KeepBoth())
        await drain(session)
        #expect(session.fileListKind == .archive)
        let before = session.runEnded
        session.open(Self.fixtures.appendingPathComponent("par2cmdline/set.par2"))
        for _ in 0..<200 where session.runEnded == before {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(session.parSet != nil)
        #expect(session.fileListKind == .recoverySet)
    }

    @Test func aWrongPasswordRetryThatNeverStartsEndsThePipeline() async {
        // A chained extraction fails on a wrong password; the window's retry cannot start
        // (the destination panel was cancelled). That is the pipeline's end: one "Extraction
        // failed", and the run no longer reads as retrying.
        let session = OperationSession()
        var notices = CompletionNotices()
        session.start(
            SessionRoute(mode: .verifyRepair),
            engine: verify(ending: .allFilesOK, result: .success(OperationSummary())))
        await drain(session)
        _ = notices.postProcessResolved(
            session.lastRunEnd, chainedIntoExtraction: true, context: context)
        session.chainIntoArchive(
            URL(fileURLWithPath: "/tmp/payload.rar"), ruleName: "Built-in Unrar",
            using: FakeExtractor(events: [
                .docStatusChanged(.extracting), .finished(.failure(.badPassword)),
            ]),
            password: NoPassword(), conflicts: KeepBoth())
        await drain(session)
        #expect(notices.runEnded(session.lastRunEnd, context: context) == nil)
        let endedBefore = session.runEnded

        session.abandonPasswordRetry()
        #expect(session.lastError == .passwordNeeded)
        #expect(session.docStatus == .extractionFailed)
        #expect(session.runEnded == endedBefore + 1, "the open queue must settle")
        #expect(session.lastRunEnd?.willRetry == false)
        // The wrong password was a real failure, unlike declining the prompt.
        #expect(session.lastRunEnd?.wasCancelled == false)
        #expect(!session.passwordPromptDeclined)
        let failed = notices.runEnded(session.lastRunEnd, context: context)
        #expect(failed?.title == "Extraction failed")
        #expect(!notices.awaitingChainedExtraction)

        // Only a wrong-password failure can be abandoned.
        let again = session.runEnded
        session.abandonPasswordRetry()
        #expect(session.runEnded == again)
    }
}
