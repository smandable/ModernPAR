import Foundation
import Testing

@testable import ModernPARCore

/// A run that ends in failure reads as failed, whatever status it had reached — above all
/// one that fails before its first row, as an extractor does when its list pass fails.
///
/// The engines here never emit anything themselves: each test starts a real run, then feeds
/// the session's fold the events in order, so nothing depends on timing.
@MainActor
struct RunFailureStatusTests {

    /// An engine of every kind whose stream stays open and silent until the run is cancelled.
    struct SilentEngine: PAR2Engine, Par2Creator, ArchiveExtractor {
        func run(_ route: SessionRoute) -> AsyncStream<EngineEvent> { AsyncStream { _ in } }
        func create(_ request: CreateRequest) -> AsyncStream<EngineEvent> {
            AsyncStream { _ in }
        }
        func extract(
            _ archive: SessionRoute, options: ExtractOptions, password: any PasswordProvider,
            conflicts: any ConflictResolver
        ) -> AsyncStream<EngineEvent> { AsyncStream { _ in } }
    }

    struct NoPassword: PasswordProvider {
        func password(forVolume name: String) async -> String? { nil }
    }

    struct CancelConflicts: ConflictResolver {
        func resolve(conflictAt url: URL) async -> ConflictPolicy { .cancel }
    }

    static let encryptedMessage =
        "This 7z archive is encrypted, and ModernPAR cannot extract encrypted 7z archives."

    private func extracting() -> OperationSession {
        let session = OperationSession()
        session.startExtract(
            SessionRoute(mode: .extractArchive), using: SilentEngine(), password: NoPassword(),
            conflicts: CancelConflicts())
        return session
    }

    // MARK: Failure before any row

    /// The encrypted-7z shape: the extractor logs its reason and finishes, before any
    /// `.extracting` or roster.
    @Test func anExtractionThatFailsBeforeItStartsReadsAsFailed() {
        let session = extracting()
        defer { session.cancel() }
        session.apply([
            .logLine(Self.encryptedMessage),
            .finished(.failure(.engine(code: 24, message: Self.encryptedMessage))),
        ])
        #expect(session.rows.isEmpty)
        #expect(!session.isBusy)
        #expect(session.docStatus == .extractionFailed)
        #expect(session.docStatus.isFailureEndState)
        #expect(session.lastRunEnd?.status == .extractionFailed)
        #expect(session.lastRunEnd?.wasCancelled == false)
        #expect(session.failureReason == Self.encryptedMessage)
        #expect(session.runEnded == 1)
    }

    /// The extractor already logged its reason: the window shows it once.
    @Test func theEnginesReasonIsLoggedOnce() {
        let session = extracting()
        defer { session.cancel() }
        session.apply([
            .logLine(Self.encryptedMessage),
            .finished(.failure(.engine(code: 24, message: Self.encryptedMessage))),
        ])
        #expect(session.log.filter { $0.contains("encrypted 7z") }.count == 1)
    }

    /// An engine that did not log its reason first still has it logged.
    @Test func aReasonTheEngineDidNotLogIsLogged() {
        let session = OperationSession()
        defer { session.cancel() }
        session.start(SessionRoute(mode: .verifyRepair), engine: SilentEngine())
        session.apply([
            .docStatusChanged(.repairing),
            .finished(.failure(.engine(code: 1, message: "rename failed"))),
        ])
        #expect(session.docStatus == .internalError)
        #expect(session.log.last == "Engine failed (code 1): rename failed")
        // Only an extractor's words are user-facing sentences.
        #expect(session.failureReason == nil)
    }

    /// A launch failure in an extraction is an extraction failure, not "The PAR file is not
    /// valid."
    @Test func anExtractionThatCannotStartReadsAsAFailedExtraction() {
        let session = extracting()
        defer { session.cancel() }
        session.apply([.finished(.failure(.launchFailed("session has no archive bookmark")))])
        #expect(session.docStatus == .extractionFailed)
        #expect(session.lastRunEnd?.status == .extractionFailed)
    }

    /// A verify that fails before claiming a status reads as failed, and one whose engine
    /// published a more specific verdict keeps it.
    @Test func verifyAndChecksumRunsFailingEarlyReadAsFailed() {
        let verify = OperationSession()
        defer { verify.cancel() }
        verify.start(SessionRoute(mode: .verifyRepair), engine: SilentEngine())
        verify.apply([.finished(.failure(.engine(code: 2, message: "recovery chunk failed")))])
        #expect(verify.docStatus == .internalError)
        #expect(verify.lastRunEnd?.status == .internalError)

        let checksum = OperationSession()
        defer { checksum.cancel() }
        checksum.start(SessionRoute(mode: .verifyRepair), engine: SilentEngine())
        checksum.apply([
            .docStatusChanged(.notChecksumFile),
            .finished(.failure(.launchFailed("the checksum file could not be used"))),
        ])
        #expect(checksum.docStatus == .notChecksumFile)
    }

    /// A create that fails before claiming a status reads as a failed create.
    @Test func aCreateFailingEarlyReadsAsFailed() {
        let session = OperationSession()
        defer { session.cancel() }
        let folder = FileManager.default.temporaryDirectory
        session.startCreate(
            CreateRequest(
                parFile: folder.appendingPathComponent("never-written.par2"), files: [],
                options: CreateOptions()),
            using: SilentEngine())
        session.apply([.finished(.failure(.engine(code: 10, message: "PAR1 create failed")))])
        #expect(session.docStatus == .createFailed)
    }

    /// An engine-reported cancel before the run claimed a status reads as cancelled.
    @Test func anEarlyEngineCancelReadsAsCancelled() {
        let session = extracting()
        defer { session.cancel() }
        session.apply([.finished(.failure(.cancelled))])
        #expect(session.docStatus == .cancelled)
    }

    /// The reason belongs to the run that failed: the next run starts without it.
    @Test func theReasonIsClearedWhenTheNextRunStarts() {
        let session = extracting()
        defer { session.cancel() }
        session.apply([.finished(.failure(.engine(code: 24, message: Self.encryptedMessage)))])
        #expect(session.failureReason != nil)
        session.startExtract(
            SessionRoute(mode: .extractArchive), using: SilentEngine(), password: NoPassword(),
            conflicts: CancelConflicts())
        #expect(session.failureReason == nil)
        #expect(session.docStatus == .waitingToStart)
    }
}
