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
        // A sentence the user can act on shows after the status line; the log keeps the
        // engine's own words.
        #expect(
            session.failureReason
                == "ModernPAR could not reach the archive. Open it again; if it is on a disk that was disconnected, connect the disk first."
        )
        #expect(
            session.log.last == "Could not start the operation: session has no archive bookmark")
    }

    /// Each launch failure the extractors report reads as a plain sentence; one not known
    /// here still does not show internal wording. A run that is not an extraction keeps its
    /// engine's reason, and is never called an extraction.
    @Test func launchFailuresReadAsPlainSentences() {
        #expect(
            OperationSession.launchFailureSentence(
                "destination must be chosen before extraction starts", extracting: true)
                == "No folder was chosen for the extracted files. Click Extract and choose one.")
        #expect(
            OperationSession.launchFailureSentence("something internal", extracting: true)
                == "The extraction could not start. Show par Output for the details.")
        #expect(
            OperationSession.launchFailureSentence("output already exists", extracting: false)
                == "Could not start the operation: output already exists")
    }

    /// Every extraction failure that has a reason carries it to the status area.
    @Test func everyExtractionFailureCarriesItsReason() {
        let cases: [(EngineError, String)] = [
            (.badPassword, "The password is wrong (or the encrypted data is damaged)."),
            (
                .passwordNeeded,
                "This archive is password-protected — enter the password to extract it."
            ),
            (.volumeMissing("movie.part2.rar"), "A required volume is missing: movie.part2.rar"),
        ]
        for (error, reason) in cases {
            let session = extracting()
            session.apply([.finished(.failure(error))])
            #expect(session.failureReason == reason)
            #expect(session.log.filter { $0 == reason }.count == 1)
            session.cancel()
        }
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

    // MARK: Placed, then failed

    /// The damaged-later-7z-folder shape: the first file extracted and placed, the second
    /// failed, the third never reached, then the run failed.
    @Test func anExtractionThatKeptSomeFilesThenFailedReadsAsPartial() {
        let session = extracting()
        defer { session.cancel() }
        let rows = ["a.txt", "b.txt", "c.txt"].map { FileEntry(name: $0) }
        let message = "The archive is damaged: Damaged 7-Zip archive"
        session.apply([
            .filesDiscovered(rows),
            .docStatusChanged(.extracting),
            .fileStatusChanged(id: rows[0].id, status: .ok),
            .fileStatusChanged(id: rows[1].id, status: .unrecoverableCorrupt),
            .extractionPlaced(URL(fileURLWithPath: "/tmp/placed-output")),
            .logLine(message),
            .finished(.failure(.engine(code: 12, message: message))),
        ])
        let tally = ExtractTally(extracted: 1, failed: 1, notReached: 1)
        #expect(session.docStatus == .extractedPartly(tally))
        #expect(session.docStatus.isFailureEndState)
        #expect(!session.docStatus.isGreenEndState)
        #expect(session.lastRunEnd?.status == .extractedPartly(tally))
        #expect(session.failureReason == message)
        #expect(session.log.filter { $0 == message }.count == 1)
        #expect(!session.parFilesAreDone)
    }

    /// The checksum-failure shape: the loop ran to the end with one entry failing in the
    /// middle, the rest was placed, and the run failed.
    @Test func anExtractionWithFailedEntriesAmongPlacedOnesReadsAsPartial() {
        let session = extracting()
        defer { session.cancel() }
        let rows = ["a.txt", "b.txt", "c.txt"].map { FileEntry(name: $0) }
        let message = "The archive data is damaged (checksum failure)."
        session.apply([
            .filesDiscovered(rows),
            .docStatusChanged(.extracting),
            .fileStatusChanged(id: rows[0].id, status: .ok),
            .fileStatusChanged(id: rows[1].id, status: .unrecoverableCorrupt),
            .fileStatusChanged(id: rows[2].id, status: .ok),
            .extractionPlaced(URL(fileURLWithPath: "/tmp/placed-output")),
            .logLine(message),
            .finished(.failure(.engine(code: 12, message: message))),
        ])
        #expect(session.docStatus == .extractedPartly(ExtractTally(extracted: 2, failed: 1)))
    }

    /// Skipped entries (links, unsupported entries) are counted apart from failed ones, and
    /// "Keep incorrectly expanded files" changes nothing in the counts: whether a damaged copy
    /// was kept is not something the extractors report.
    @Test func skippedAndKeptBrokenRowsAreCountedApart() {
        let session = OperationSession()
        defer { session.cancel() }
        var options = ExtractOptions()
        options.keepBrokenFiles = true
        session.startExtract(
            SessionRoute(mode: .extractArchive), using: SilentEngine(), options: options,
            password: NoPassword(), conflicts: CancelConflicts())
        let rows = ["a.txt", "link", "c.txt", "d.txt"].map { FileEntry(name: $0) }
        session.apply([
            .filesDiscovered(rows),
            .fileStatusChanged(id: rows[0].id, status: .ok),
            .fileStatusChanged(id: rows[1].id, status: .notInSet),
            .fileStatusChanged(id: rows[2].id, status: .unrecoverableCorrupt),
            .fileStatusChanged(id: rows[3].id, status: .ok),
            .extractionPlaced(URL(fileURLWithPath: "/tmp/placed-output")),
            .finished(.failure(.engine(code: 12, message: "damaged"))),
        ])
        #expect(
            session.docStatus
                == .extractedPartly(
                    ExtractTally(extracted: 2, failed: 1, skipped: 1)))
    }

    /// Every row extracted and placed, and the run still failed: not a bare failure.
    @Test func aRunThatPlacedEveryRowButFailedSaysSo() {
        let session = extracting()
        defer { session.cancel() }
        let rows = ["a.txt", "b.txt"].map { FileEntry(name: $0) }
        session.apply([
            .filesDiscovered(rows),
            .fileStatusChanged(id: rows[0].id, status: .ok),
            .fileStatusChanged(id: rows[1].id, status: .ok),
            .extractionPlaced(URL(fileURLWithPath: "/tmp/placed-output")),
            .finished(.failure(.engine(code: 12, message: "trailing data is damaged"))),
        ])
        #expect(session.docStatus == .extractedPartly(ExtractTally(extracted: 2)))
        #expect(session.docStatus.isFailureEndState)
    }

    /// Nothing extracted, or nothing placed: a plain failure.
    @Test func aFailureThatDeliveredNothingIsNotPartial() {
        let rows = ["a.txt", "b.txt"].map { FileEntry(name: $0) }

        let placedNothingGood = extracting()
        defer { placedNothingGood.cancel() }
        placedNothingGood.apply([
            .filesDiscovered(rows),
            .fileStatusChanged(id: rows[0].id, status: .unrecoverableCorrupt),
            .extractionPlaced(URL(fileURLWithPath: "/tmp/placed-output")),
            .finished(.failure(.engine(code: 12, message: "damaged"))),
        ])
        #expect(placedNothingGood.docStatus == .extractionFailed)

        let notPlaced = extracting()
        defer { notPlaced.cancel() }
        notPlaced.apply([
            .filesDiscovered(rows),
            .fileStatusChanged(id: rows[0].id, status: .ok),
            .finished(.failure(.engine(code: 12, message: "damaged"))),
        ])
        #expect(notPlaced.docStatus == .extractionFailed)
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
