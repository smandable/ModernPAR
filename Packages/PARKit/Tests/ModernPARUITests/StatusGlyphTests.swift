import SwiftUI
import Testing

@testable import ModernPARCore
@testable import ModernPARUI

/// The status bar marks an outcome with a glyph beside its primary-colour text, and shows how
/// far a run has got as a figure.
struct StatusGlyphTests {
    @Test func successHasAGreenCheckMark() {
        #expect(StatusGlyph(.allFilesOK)?.systemName == "checkmark.circle.fill")
        #expect(StatusGlyph(.restoredSuccessfully)?.color == .green)
        #expect(StatusGlyph(.extractedSuccessfully)?.systemName == "checkmark.circle.fill")
    }

    @Test func failureHasARedOctagon() {
        for status: DocStatus in [
            .needMoreRecovery(blocks: 3), .cannotRestore, .extractionFailed, .createFailed,
            .notValid, .internalError, .unreliableChecksums,
        ] {
            #expect(StatusGlyph(status)?.systemName == "xmark.octagon.fill")
            #expect(StatusGlyph(status)?.color == .red)
        }
    }

    @Test func aPossibleRepairHasAYellowTriangle() {
        #expect(StatusGlyph(.repairNeeded)?.systemName == "exclamationmark.triangle.fill")
        #expect(StatusGlyph(.repairNeeded)?.color == .yellow)
    }

    @Test func statesThatAreNoOutcomeHaveNone() {
        for status: DocStatus in [.waitingToStart, .checking, .repairing, .cancelled] {
            #expect(StatusGlyph(status) == nil)
        }
    }

    @Test func aRunningStatusShowsItsPercentage() {
        #expect(
            StatusProgressText.make("Verifying the files…", progress: 0.425, isBusy: true)
                == "Verifying the files… 42%")
        #expect(
            StatusProgressText.make("Repairing files…", progress: 1, isBusy: true)
                == "Repairing files… 100%")
    }

    @Test func noFigureBeforeTheRunHasProgressOrOnceItIsOver() {
        #expect(StatusProgressText.make("Starting", progress: 0, isBusy: true) == "Starting")
        #expect(
            StatusProgressText.make("All files are correct.", progress: 1, isBusy: false)
                == "All files are correct.")
    }
}
