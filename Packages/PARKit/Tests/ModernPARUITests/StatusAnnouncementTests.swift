import ModernPARCore
import SwiftUI
import Testing

@testable import ModernPARUI

/// What VoiceOver hears from the status line (v1.2): one announcement per outcome, never
/// during progress, success and failure said in words.
struct StatusAnnouncementTests {
    @Test func aFinishedRunIsAnnouncedOnceWhenBothStatusAndBusyChange() {
        var announcer = OutcomeAnnouncer()
        _ = announcer.observe(.waitingToStart, isBusy: false)
        #expect(announcer.observe(.checking, isBusy: true) == nil)
        // The engine publishes the outcome while the run is still winding down …
        #expect(announcer.observe(.allFilesOK, isBusy: true) == nil)
        // … and it is announced when the window settles.
        #expect(
            announcer.observe(.allFilesOK, isBusy: false)
                == "Succeeded. All files checked out fine.")
        // The status and busy observers both fire for that one change: no second announcement.
        #expect(announcer.observe(.allFilesOK, isBusy: false) == nil)
    }

    @Test func aRunEndingWhereTheLastOneDidIsAnnouncedAgain() {
        var announcer = OutcomeAnnouncer()
        _ = announcer.observe(.extractionFailed, isBusy: false)
        _ = announcer.observe(.extractionFailed, isBusy: true)
        #expect(announcer.observe(.extractionFailed, isBusy: false) == "Failed. Extraction failed.")
    }

    @Test func outcomesReachedWithoutARunAreAnnounced() {
        // A declined folder grant and an open failure change the status without a busy run.
        var announcer = OutcomeAnnouncer()
        _ = announcer.observe(.waitingToStart, isBusy: false)
        let declined = announcer.observe(.folderAccessNeeded, isBusy: false)
        #expect(declined?.hasPrefix("Folder access needed") == true)
        #expect(announcer.observe(.notValid, isBusy: false) == "Failed. The PAR file is not valid.")
    }

    @Test func theStateAWindowOpensInIsNotAnnounced() {
        // The status bar seeds the announcer on appear and ignores the answer; afterwards the
        // same state says nothing.
        var restored = OutcomeAnnouncer()
        _ = restored.observe(.restoredSuccessfully, isBusy: false)
        #expect(restored.observe(.restoredSuccessfully, isBusy: false) == nil)
    }

    @Test func aWrongPasswordAboutToBeAskedAgainIsNotAnnounced() {
        var announcer = OutcomeAnnouncer()
        _ = announcer.observe(.waitingToStart, isBusy: false)
        _ = announcer.observe(.extracting, isBusy: true)
        #expect(
            announcer.observe(.extractionFailed, isBusy: false, retryingPassword: true) == nil)
        // The retry runs; its own end is announced.
        _ = announcer.observe(.waitingToStart, isBusy: true)
        #expect(
            announcer.observe(.extractedSuccessfully, isBusy: false)?.hasPrefix("Succeeded.")
                == true)
    }

    @Test func anAbandonedPasswordRetryIsAnnouncedThen() {
        var announcer = OutcomeAnnouncer()
        _ = announcer.observe(.waitingToStart, isBusy: false)
        _ = announcer.observe(.extracting, isBusy: true)
        #expect(
            announcer.observe(.extractionFailed, isBusy: false, retryingPassword: true) == nil)
        // The retry never started (destination panel cancelled): the failure stands.
        #expect(
            announcer.observe(.extractionFailed, isBusy: false, retryingPassword: false)
                == "Failed. Extraction failed.")
        #expect(announcer.observe(.extractionFailed, isBusy: false) == nil)
    }

    @Test func aDeclinedPasswordPromptIsNotAnnounced() {
        // Cancel at the password prompt: the user's own cancel, though the status reads
        // "Extraction failed" — in a chained retry, and as the window closes.
        var announcer = OutcomeAnnouncer()
        _ = announcer.observe(.waitingToStart, isBusy: false, sequence: 1)
        _ = announcer.observe(.extracting, isBusy: true, sequence: 1)
        #expect(
            announcer.observe(.extractionFailed, isBusy: false, retryingPassword: true, sequence: 2)
                == nil)
        _ = announcer.observe(.extracting, isBusy: true, sequence: 2)
        #expect(
            announcer.observe(.extractionFailed, isBusy: false, declinedPrompt: true, sequence: 3)
                == nil)
        #expect(
            announcer.observe(.extractionFailed, isBusy: false, declinedPrompt: true, sequence: 3)
                == nil)
        var closing = OutcomeAnnouncer()
        _ = closing.observe(.extracting, isBusy: true)
        #expect(closing.leaving(.extractionFailed, isBusy: false, declinedPrompt: true) == nil)
        // The next run's outcome is announced as usual.
        _ = announcer.observe(.extracting, isBusy: true, sequence: 3)
        #expect(announcer.observe(.extractedSuccessfully, isBusy: false, sequence: 4) != nil)
    }

    @Test func aRepeatedFolderGrantOutcomeIsAnnouncedAgain() {
        // A second decline (or a chosen folder that does not cover the set) ends where the
        // first did, never busy; the pipeline-end counter still moves.
        var announcer = OutcomeAnnouncer()
        _ = announcer.observe(.waitingToStart, isBusy: false, sequence: 0)
        let first = announcer.observe(.folderAccessNeeded, isBusy: false, sequence: 1)
        #expect(first?.hasPrefix("Folder access needed") == true)
        #expect(announcer.observe(.folderAccessNeeded, isBusy: false, sequence: 1) == nil)
        #expect(announcer.observe(.folderAccessNeeded, isBusy: false, sequence: 2) == first)
    }

    @Test func aRunEndChangingStatusBusyAndCounterAtOnceIsAnnouncedOnce() {
        var announcer = OutcomeAnnouncer()
        _ = announcer.observe(.waitingToStart, isBusy: false, sequence: 4)
        _ = announcer.observe(.checking, isBusy: true, sequence: 4)
        // The three observers fire for one change.
        #expect(announcer.observe(.allFilesOK, isBusy: false, sequence: 5) != nil)
        #expect(announcer.observe(.allFilesOK, isBusy: false, sequence: 5) == nil)
        #expect(announcer.observe(.allFilesOK, isBusy: false, sequence: 5) == nil)
    }

    @Test func aWindowClosingOnItsOutcomeStillAnnouncesIt() {
        // Closing after automatic post-processing: the window goes as soon as the status
        // turns green, while the run is still winding down.
        var closing = OutcomeAnnouncer()
        _ = closing.observe(.waitingToStart, isBusy: false)
        _ = closing.observe(.extracting, isBusy: true)
        #expect(closing.observe(.extractedSuccessfully, isBusy: true) == nil)
        #expect(
            closing.leaving(.extractedSuccessfully, isBusy: true)?.hasPrefix("Succeeded.") == true)
        // The window can go before the status bar ever observed the green status.
        var unseen = OutcomeAnnouncer()
        _ = unseen.observe(.extracting, isBusy: true)
        #expect(unseen.leaving(.extractedSuccessfully, isBusy: true) != nil)

        // Already announced, or nothing to announce: silent.
        var settled = OutcomeAnnouncer()
        _ = settled.observe(.checking, isBusy: true)
        _ = settled.observe(.allFilesOK, isBusy: false)
        #expect(settled.leaving(.allFilesOK, isBusy: false) == nil)
        var midRun = OutcomeAnnouncer()
        _ = midRun.observe(.checking, isBusy: true)
        #expect(midRun.leaving(.checking, isBusy: true) == nil)
        var cancelling = OutcomeAnnouncer()
        _ = cancelling.observe(.cancelled, isBusy: true)
        #expect(cancelling.leaving(.cancelled, isBusy: false) == nil)
        #expect(
            midRun.leaving(.extractionFailed, isBusy: false, retryingPassword: true) == nil)
    }

    @Test func passingStatesAreNotOutcomes() {
        let passing: [DocStatus] = [
            .waitingToStart, .newParFileNeeded, .checking, .repairing, .extracting, .creating,
        ]
        for status in passing {
            #expect(!status.isRunOutcome, "\(status)")
            var announcer = OutcomeAnnouncer()
            _ = announcer.observe(.checking, isBusy: true)
            #expect(announcer.observe(status, isBusy: false) == nil, "\(status)")
        }
        let outcomes: [DocStatus] = [
            .allFilesOK, .restoredSuccessfully, .cancelled, .repairNeeded, .notValid,
            .folderAccessNeeded, .needMoreRecovery(blocks: 3), .extractedSuccessfully,
            .extractionFailed, .createdSuccessfully, .createFailed,
        ]
        for status in outcomes { #expect(status.isRunOutcome, "\(status)") }
    }

    @Test func spokenLabelsSaySuccessAndFailureInWords() {
        #expect(DocStatus.allFilesOK.spokenLabel == "Succeeded. " + DocStatus.allFilesOK.label)
        #expect(DocStatus.notValid.spokenLabel == "Failed. " + DocStatus.notValid.label)
        // Neither: the line alone.
        #expect(DocStatus.cancelled.spokenLabel == "Canceled.")
        #expect(DocStatus.repairNeeded.spokenLabel == DocStatus.repairNeeded.label)
    }

    @Test func createMessagesSayTheirColourInWords() {
        #expect(SpokenMessage.text("No files.", color: .red) == "Error: No files.")
        #expect(SpokenMessage.text("2 skipped.", color: .orange) == "Warning: 2 skipped.")
        #expect(SpokenMessage.text("Ready.", color: .secondary) == "Ready.")
    }

    /// A checksum check's status line says files do not match only when something is damaged
    /// or missing; otherwise it says the check could not cover every file.
    /// The checksum header's link fact names the real file and says its folder is checked.
    @Test func checksumHeaderSaysWhereALinkedListIs() {
        let file = URL(fileURLWithPath: "/Volumes/Media/sub/master.sfv")
        #expect(
            ChecksumHeader.linkFact(for: file)
                == "Link to /Volumes/Media/sub/master.sfv: files beside it are checked")
    }

    @Test func checksumStatusLineSaysWhatHappened() {
        #expect(
            DocStatus.checksumMismatch(ChecksumTally(damaged: 1, missing: 2)).label
                == "Files do not match their checksums: 1 damaged, 2 missing.")
        #expect(
            DocStatus.checksumMismatch(ChecksumTally(missing: 1, notChecked: 1)).label
                == "Files do not match their checksums: 1 missing, 1 not checked.")
        #expect(
            DocStatus.checksumMismatch(ChecksumTally(notChecked: 2)).label
                == "Not every file could be checked: 2 not checked.")
        #expect(
            DocStatus.checksumMismatch(ChecksumTally(unreadable: 1, linesNotUnderstood: 3)).label
                == "Not every file could be checked: 1 unreadable, 3 lines not understood.")
        #expect(
            DocStatus.checksumMismatch(ChecksumTally(notChecked: 2)).spokenLabel
                == "Failed. Not every file could be checked: 2 not checked.")
    }
}
