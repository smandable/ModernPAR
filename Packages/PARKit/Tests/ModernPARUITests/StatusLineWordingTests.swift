import ModernPARCore
import Testing

@testable import ModernPARUI

/// The status line describes an outcome in the same words as the notification for it, and
/// says "repair", never "restore", for a set.
struct StatusLineWordingTests {
    @Test func verifyAndRepairOutcomesUseTheNotificationsWords() {
        #expect(DocStatus.allFilesOK.label == "All files are correct.")
        #expect(DocStatus.repairing.label == "Repairing files…")
        #expect(DocStatus.restoredSuccessfully.label == "Repair complete.")
        #expect(
            DocStatus.onlyNonRecoverableMissing.label
                == "Only files without recovery data are missing.")
        #expect(DocStatus.cannotRestore.label == "Repair not possible.")
    }

    @Test func renamesAreSaidTheWayTheNotificationsSayThem() {
        #expect(
            DocStatus.allFilesOKWithRenames.label
                == "All files are correct; misnamed files got their names back.")
        #expect(
            DocStatus.restoredWithRenames.label
                == "Repair complete; misnamed files got their names back.")
        #expect(
            DocStatus.onlyNonRecoverableMissingWithRenames.label
                == "Only files without recovery data are missing; misnamed files got their names back."
        )
    }

    @Test func largeCountsAreGroupedAsTheHeaderGroupsThem() {
        // "1,287" in an English locale; whatever grouping the user's locale uses.
        #expect(
            DocStatus.needMoreRecovery(blocks: 1287).label
                == "Repair not possible: \(1287.formatted()) more recovery blocks needed.")
        #expect(
            DocStatus.needMoreFiles(count: 1200).label
                == "Repair not possible: \(1200.formatted()) more recovery files needed.")
    }

    @Test func repairNotPossibleSaysHowMuchMoreIsNeeded() {
        #expect(
            DocStatus.needMoreRecovery(blocks: 3).label
                == "Repair not possible: 3 more recovery blocks needed.")
        #expect(
            DocStatus.needMoreRecovery(blocks: 1).label
                == "Repair not possible: 1 more recovery block needed.")
        #expect(
            DocStatus.needMoreFiles(count: 2).label
                == "Repair not possible: 2 more recovery files needed.")
        #expect(
            DocStatus.needMoreFiles(count: 1).label
                == "Repair not possible: 1 more recovery file needed.")
    }

    @Test func aCreateWindowWithFilesAndAnInternalErrorSayWhatComesNext() {
        #expect(DocStatus.newParFileNeeded.label == "Ready to create.")
        #expect(
            DocStatus.internalError.label
                == "Something went wrong. Show the Log for the details.")
    }

    @Test func voiceOverHearsTheNewWordsOnce() {
        #expect(DocStatus.restoredSuccessfully.spokenLabel == "Succeeded. Repair complete.")
        #expect(
            DocStatus.needMoreRecovery(blocks: 2).spokenLabel
                == "Failed. Repair not possible: 2 more recovery blocks needed.")
    }

    @Test func noSetStatusSaysRestore() {
        let statuses: [DocStatus] = [
            .waitingToStart, .cancelled, .newParFileNeeded, .checking, .allFilesOK,
            .allFilesOKWithRenames, .repairing, .restoredSuccessfully, .restoredWithRenames,
            .repairNeeded, .needMoreRecovery(blocks: 1), .needMoreFiles(count: 1),
            .cannotRestore, .onlyNonRecoverableMissing, .onlyNonRecoverableMissingWithRenames,
            .notValid, .unreliableChecksums, .internalError,
        ]
        for status in statuses {
            #expect(!status.label.lowercased().contains("restor"), "\(status)")
        }
    }
}
