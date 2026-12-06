import Foundation
import Testing

@testable import ModernPARCore

/// The "operation finished" notification rules: one notice per verify, repair or create
/// pipeline, the right words for every outcome, and no double posts with post-processing
/// extraction or unattended-mode failure notifications.
struct CompletionNoticesTests {
    let anchor = URL(fileURLWithPath: "/tmp/sets/movie.par2")

    func context(unattended: Bool = false, name: String = "movie.par2") -> CompletionNoticeContext {
        CompletionNoticeContext(documentName: name, revealURL: anchor, unattended: unattended)
    }

    /// A green, successful verify/repair end (the post-processing trigger).
    func green(_ sequence: Int, _ status: DocStatus) -> RunEnd {
        RunEnd(sequence: sequence, kind: .verifyRepair, status: status, triggersPostProcess: true)
    }

    /// A fresh tracker's notice for one run end.
    func notice(
        _ kind: RunEnd.Kind, _ status: DocStatus, triggersPostProcess: Bool = false,
        unattended: Bool = false
    ) -> CompletionNotice? {
        var notices = CompletionNotices()
        return notices.runEnded(
            RunEnd(
                sequence: 1, kind: kind, status: status,
                triggersPostProcess: triggersPostProcess),
            context: context(unattended: unattended))
    }

    // MARK: - Every outcome

    @Test func allFilesCorrect() throws {
        var notices = CompletionNotices()
        // A green verify waits for the post-processing decision…
        #expect(
            notices.runEnded(
                RunEnd(
                    sequence: 1, kind: .verifyRepair, status: .allFilesOK,
                    triggersPostProcess: true),
                context: context()) == nil)
        // …and posts when nothing chains.
        let postedResult = notices.postProcessResolved(
            green(1, .allFilesOK), chainedIntoExtraction: false, context: context())
        let posted = try #require(postedResult)
        #expect(posted.outcome == .allFilesOK)
        #expect(posted.title == "All files are correct")
        #expect(posted.body.contains("“movie.par2”"))
        #expect(posted.revealURL == anchor)
    }

    @Test func renamedOnlyCountsAsCorrect() throws {
        let posted = try #require(
            CompletionNotices.verifyNotice(status: .allFilesOKWithRenames, context: context()))
        #expect(posted.outcome == .allFilesOK)
        #expect(posted.body.contains("names back"))
    }

    @Test func repaired() throws {
        for status in [DocStatus.restoredSuccessfully, .restoredWithRenames] {
            let posted = try #require(
                CompletionNotices.verifyNotice(status: status, context: context()))
            #expect(posted.outcome == .repaired)
            #expect(posted.title == "Repair complete")
            #expect(posted.body.hasPrefix("“movie.par2” was repaired"))
            #expect(posted.revealURL == anchor)
        }
    }

    @Test func repairNeededWhenAutomaticRepairIsOff() throws {
        let posted = try #require(notice(.verifyRepair, .repairNeeded))
        #expect(posted.outcome == .repairNeeded)
        #expect(posted.title == "Repair needed")
        #expect(posted.revealURL == anchor)
    }

    @Test func repairNotPossibleCarriesTheBlocksNeededFigure() throws {
        let three = try #require(notice(.verifyRepair, .needMoreRecovery(blocks: 3)))
        #expect(three.outcome == .repairNotPossible)
        #expect(three.title == "Repair not possible")
        #expect(three.body == "“movie.par2” needs 3 more recovery blocks.")
        #expect(three.revealURL == anchor)  // the user goes to fetch more recovery data
        let one = try #require(notice(.verifyRepair, .needMoreRecovery(blocks: 1)))
        #expect(one.body == "“movie.par2” needs 1 more recovery block.")
        let many = try #require(notice(.verifyRepair, .needMoreRecovery(blocks: 1287)))
        #expect(many.body == "“movie.par2” needs \(1287.formatted()) more recovery blocks.")
        // PAR1 counts whole recovery files.
        let files = try #require(notice(.verifyRepair, .needMoreFiles(count: 2)))
        #expect(files.outcome == .repairNotPossible)
        #expect(files.body == "“movie.par2” needs 2 more recovery files.")
        let hopeless = try #require(notice(.verifyRepair, .cannotRestore))
        #expect(hopeless.body == "“movie.par2” cannot be repaired from these recovery files.")
        for status in [
            DocStatus.cannotRestore, .onlyNonRecoverableMissing,
            .onlyNonRecoverableMissingWithRenames,
        ] {
            #expect(notice(.verifyRepair, status)?.outcome == .repairNotPossible)
        }
    }

    @Test func parSetCreated() throws {
        let created = URL(fileURLWithPath: "/tmp/sets/new.par2")
        var notices = CompletionNotices()
        let postedResult = notices.runEnded(
            RunEnd(sequence: 1, kind: .create, status: .createdSuccessfully),
            context: CompletionNoticeContext(
                documentName: "new.par2", revealURL: created, unattended: false))
        let posted = try #require(postedResult)
        #expect(posted.outcome == .created)
        #expect(posted.title == "PAR set created")
        #expect(posted.body == "“new.par2” is ready.")
        #expect(posted.revealURL == created)
    }

    @Test func failedHasNoShowInFinder() throws {
        for status in [DocStatus.notValid, .internalError, .unreliableChecksums] {
            let posted = try #require(notice(.verifyRepair, status))
            #expect(posted.outcome == .failed)
            #expect(posted.title == "Verify failed")
            #expect(posted.revealURL == nil)
        }
        let create = try #require(notice(.create, .createFailed))
        #expect(create.outcome == .failed)
        #expect(create.title == "Could not create the PAR set")
        #expect(create.revealURL == nil)
    }

    @Test func runningAndIdleStatusesNeverNotify() {
        for status in [
            DocStatus.waitingToStart, .folderAccessNeeded, .checking, .repairing, .creating,
            .newParFileNeeded,
        ] {
            #expect(notice(.verifyRepair, status) == nil)
            #expect(notice(.create, status) == nil)
        }
    }

    // MARK: - Exactly one per pipeline

    @Test func aCancelledRunPostsNothing() {
        for kind in [RunEnd.Kind.verifyRepair, .create, .extract] {
            var notices = CompletionNotices()
            #expect(
                notices.runEnded(
                    RunEnd(sequence: 1, kind: kind, status: .cancelled, wasCancelled: true),
                    context: context()) == nil)
        }
        // An engine-reported cancel that left another status on screen still posts nothing.
        var notices = CompletionNotices()
        #expect(
            notices.runEnded(
                RunEnd(
                    sequence: 1, kind: .verifyRepair, status: .repairNeeded,
                    wasCancelled: true),
                context: context()) == nil)
    }

    @Test func eachRunEndPostsOnceAndAParseOnlyOpenPostsNothing() {
        var notices = CompletionNotices()
        let end = RunEnd(sequence: 4, kind: .verifyRepair, status: .needMoreRecovery(blocks: 2))
        #expect(notices.runEnded(end, context: context()) != nil)
        // runEnded bumps again with no new run (a later parse-only open, a declined grant):
        // the old end is not reposted.
        #expect(notices.runEnded(end, context: context()) == nil)
        #expect(notices.runEnded(nil, context: context()) == nil)
    }

    @Test func aChainedExtractionsNotificationReplacesTheVerifyOne() {
        var notices = CompletionNotices()
        #expect(
            notices.runEnded(
                RunEnd(
                    sequence: 1, kind: .verifyRepair, status: .restoredSuccessfully,
                    triggersPostProcess: true),
                context: context()) == nil)
        #expect(
            notices.postProcessResolved(
                green(1, .restoredSuccessfully), chainedIntoExtraction: true, context: context())
                == nil)
        #expect(notices.awaitingChainedExtraction)
        // Success: the window's existing "Extraction finished" notification is the one.
        #expect(
            notices.runEnded(
                RunEnd(sequence: 2, kind: .extract, status: .extractedSuccessfully),
                context: context(name: "movie.rar")) == nil)
        #expect(!notices.awaitingChainedExtraction)
    }

    @Test func aChainedExtractionThatFailsPostsOneFailure() throws {
        var notices = CompletionNotices()
        _ = notices.runEnded(
            RunEnd(
                sequence: 1, kind: .verifyRepair, status: .allFilesOK,
                triggersPostProcess: true),
            context: context())
        _ = notices.postProcessResolved(
            green(1, .allFilesOK), chainedIntoExtraction: true, context: context())
        // A wrong password re-prompts and re-runs: not the end yet.
        #expect(
            notices.runEnded(
                RunEnd(sequence: 2, kind: .extract, status: .extractionFailed, willRetry: true),
                context: context(name: "movie.rar")) == nil)
        let failedResult = notices.runEnded(
            RunEnd(sequence: 3, kind: .extract, status: .extractionFailed),
            context: context(name: "movie.rar"))
        let failed = try #require(failedResult)
        #expect(failed.title == "Extraction failed")
        #expect(failed.body == "“movie.rar” could not be extracted.")
        #expect(failed.revealURL == nil)
        // The pipeline is over: a later standalone extraction run is not this tracker's.
        #expect(
            notices.runEnded(
                RunEnd(sequence: 4, kind: .extract, status: .extractionFailed),
                context: context(name: "movie.rar")) == nil)
    }

    @Test func aChainedExtractionThatKeptSomeFilesSaysItWasPartial() throws {
        var notices = CompletionNotices()
        _ = notices.postProcessResolved(
            green(1, .allFilesOK), chainedIntoExtraction: true, context: context())
        let partial = notices.runEnded(
            RunEnd(
                sequence: 2, kind: .extract,
                status: .extractedPartly(ExtractTally(extracted: 1, failed: 2))),
            context: context(name: "movie.7z"))
        let notice = try #require(partial)
        #expect(notice.title == "Extraction failed")
        #expect(notice.body == "“movie.7z” was only partly extracted.")

        _ = notices.postProcessResolved(
            green(3, .allFilesOK), chainedIntoExtraction: true, context: context())
        let placedAll = notices.runEnded(
            RunEnd(
                sequence: 4, kind: .extract, status: .extractedPartly(ExtractTally(extracted: 3))
            ),
            context: context(name: "movie.7z"))
        #expect(
            placedAll?.body
                == "“movie.7z” was extracted, but the extraction ended with an error, so some of it may be missing."
        )
    }

    @Test func aCancelledChainPostsNothing() {
        var notices = CompletionNotices()
        _ = notices.runEnded(
            RunEnd(
                sequence: 1, kind: .verifyRepair, status: .allFilesOK,
                triggersPostProcess: true),
            context: context())
        _ = notices.postProcessResolved(
            green(1, .allFilesOK), chainedIntoExtraction: true, context: context())
        #expect(
            notices.runEnded(
                RunEnd(sequence: 2, kind: .extract, status: .cancelled, wasCancelled: true),
                context: context()) == nil)
        #expect(!notices.awaitingChainedExtraction)
    }

    @Test func aStandaloneExtractionIsLeftToTheExistingNotifications() {
        for status in [DocStatus.extractedSuccessfully, .extractionFailed] {
            #expect(notice(.extract, status) == nil)
        }
    }

    @Test func aNewVerifyEndsAChainThatNeverFinished() {
        var notices = CompletionNotices()
        _ = notices.postProcessResolved(
            green(1, .allFilesOK), chainedIntoExtraction: true, context: context())
        // The chained extraction never ran (say its folder grant was declined); the next
        // verify starts a new pipeline.
        #expect(
            notices.runEnded(
                RunEnd(sequence: 2, kind: .verifyRepair, status: .repairNeeded),
                context: context())?.outcome == .repairNeeded)
        #expect(!notices.awaitingChainedExtraction)
    }

    // MARK: - Unattended mode

    @Test func unattendedFailuresAreLeftToTheUnattendedNotification() {
        // The set window already posts "ModernPAR could not process …" for these.
        for status in [
            DocStatus.needMoreRecovery(blocks: 2), .needMoreFiles(count: 1), .cannotRestore,
            .notValid, .internalError, .unreliableChecksums,
        ] {
            #expect(status.isFailureEndState)
            #expect(notice(.verifyRepair, status, unattended: true) == nil)
        }
        // So is a chained extraction's failure.
        var notices = CompletionNotices()
        _ = notices.postProcessResolved(
            green(1, .allFilesOK), chainedIntoExtraction: true, context: context(unattended: true))
        #expect(
            notices.runEnded(
                RunEnd(sequence: 1, kind: .extract, status: .extractionFailed),
                context: context(unattended: true)) == nil)
    }

    @Test func unattendedSuccessesAndCreateFailuresStillPost() {
        #expect(
            notice(.verifyRepair, .restoredSuccessfully, unattended: true)?.outcome == .repaired)
        #expect(notice(.verifyRepair, .repairNeeded, unattended: true)?.outcome == .repairNeeded)
        #expect(
            notice(.verifyRepair, .onlyNonRecoverableMissing, unattended: true)?.outcome
                == .repairNotPossible)
        // The create window has no unattended notification of its own.
        #expect(notice(.create, .createFailed, unattended: true)?.outcome == .failed)
        #expect(notice(.create, .createdSuccessfully, unattended: true)?.outcome == .created)
    }

    // MARK: - Show in Finder

    @Test func showInFinderFallsBackToTheSetsFolderOnceTheParFilesAreTrashed() {
        let folder = URL(fileURLWithPath: "/tmp/sets", isDirectory: true)
        let present: Set<String> = [folder.path, anchor.path]
        // The set is still there: select it.
        #expect(
            RevealAction.choose(file: anchor, folder: folder, exists: { present.contains($0.path) })
                == .selectFile(anchor))
        // "Move PAR files to the Trash" took the anchor away (at post time, or by the time
        // the user clicks): open the set's folder instead of revealing a dead path.
        #expect(
            RevealAction.choose(file: anchor, folder: folder, exists: { $0.path == folder.path })
                == .openFolder(folder))
        // Posted with the anchor already gone: no file, the folder.
        #expect(
            RevealAction.choose(file: nil, folder: folder, exists: { $0.path == folder.path })
                == .openFolder(folder))
        // The folder itself is gone too: nothing to show (the click beeps).
        #expect(
            RevealAction.choose(file: anchor, folder: folder, exists: { _ in false }) == .nothing)
        // Never a path outside the set's folder.
        let elsewhere = URL(fileURLWithPath: "/tmp/other/movie.par2")
        #expect(
            RevealAction.choose(file: elsewhere, folder: folder, exists: { _ in true })
                == .openFolder(folder))
        #expect(
            RevealAction.choose(
                file: URL(fileURLWithPath: "/tmp/sets-2/movie.par2"), folder: folder,
                exists: { _ in true }) == .openFolder(folder))
    }

    @Test func aNoticeCarriesTheSetsFolderButAFailureRevealsNothing() throws {
        let folder = URL(fileURLWithPath: "/tmp/sets", isDirectory: true)
        let trashed = CompletionNoticeContext(
            documentName: "movie.par2", revealURL: nil, revealFolder: folder, unattended: false)
        let repaired = try #require(
            CompletionNotices.verifyNotice(status: .restoredSuccessfully, context: trashed))
        #expect(repaired.revealURL == nil)
        #expect(repaired.revealFolder == folder)
        #expect(repaired.canReveal)
        let failed = try #require(
            CompletionNotices.verifyNotice(status: .notValid, context: trashed))
        #expect(!failed.canReveal)
        let createFailed = try #require(
            CompletionNotices.createNotice(status: .createFailed, context: trashed))
        #expect(!createFailed.canReveal)
    }

    // MARK: - Presentation

    @Test func runFinishedNoticesAreQuietWhileTheAppIsActive() {
        #expect(NoticePresentation.choose(isRunFinished: true, appIsActive: true) == .listOnly)
        #expect(
            NoticePresentation.choose(isRunFinished: true, appIsActive: false) == .bannerAndSound)
        // "Extraction finished" and unattended failures keep their banner and sound.
        #expect(
            NoticePresentation.choose(isRunFinished: false, appIsActive: true) == .bannerAndSound)
        #expect(
            NoticePresentation.choose(isRunFinished: false, appIsActive: false) == .bannerAndSound)
    }
}
