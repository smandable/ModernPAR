import ModernPARCore
import Testing

@testable import ModernPARUI

/// What an empty file list and the status line say when a run ends before any file is listed.
struct EmptyListPlaceholderTests {

    @Test func aWindowWithNothingOpenKeepsTheOpenPrompt() {
        #expect(
            EmptyListPlaceholder.make(
                openedName: nil, rowCount: 0, kind: .recoverySet, docStatus: .waitingToStart,
                isBusy: false) == nil)
    }

    @Test func aListWithRowsShowsNoPlaceholder() {
        #expect(
            EmptyListPlaceholder.make(
                openedName: "a.7z", rowCount: 2, kind: .archive, docStatus: .extractionFailed,
                isBusy: false) == nil)
    }

    /// The encrypted-7z window: the archive's name, and that it failed before any file.
    @Test func anArchiveThatFailedBeforeAnyRowSaysSo() throws {
        let placeholder = try #require(
            EmptyListPlaceholder.make(
                openedName: "encrypted.7z", rowCount: 0, kind: .archive,
                docStatus: .extractionFailed, isBusy: false))
        #expect(placeholder.title == "encrypted.7z")
        #expect(placeholder.message == "Failed before any file was listed. Nothing was extracted.")
        #expect(!placeholder.message.contains("No PAR set open"))
    }

    /// The same shape for a set or checksum file that could not be read.
    @Test func aSetOrChecksumFileThatFailedSaysSo() throws {
        for (kind, status) in [
            (FileListKind.recoverySet, DocStatus.notValid),
            (.checksumList, .notChecksumFile),
        ] {
            let placeholder = try #require(
                EmptyListPlaceholder.make(
                    openedName: "set.par2", rowCount: 0, kind: kind, docStatus: status,
                    isBusy: false))
            #expect(placeholder.message == "Failed before any file was listed.")
        }
    }

    @Test func anArchiveWaitingOrReadingSaysWhere() throws {
        let staged = try #require(
            EmptyListPlaceholder.make(
                openedName: "a.rar", rowCount: 0, kind: .archive, docStatus: .waitingToStart,
                isBusy: false))
        #expect(staged.message == "Not extracted yet.")
        let reading = try #require(
            EmptyListPlaceholder.make(
                openedName: "a.rar", rowCount: 0, kind: .archive, docStatus: .waitingToStart,
                isBusy: true))
        #expect(reading.message == "Reading the archive…")
    }

    @Test func theStatusLineCarriesTheEnginesReason() {
        #expect(
            DocStatus.line(
                DocStatus.extractionFailed.label, detail: "This 7z archive is encrypted.")
                == "Extraction failed. This 7z archive is encrypted.")
        #expect(DocStatus.line("Extraction failed.", detail: nil) == "Extraction failed.")
        #expect(DocStatus.line("Extraction failed.", detail: "") == "Extraction failed.")
    }

    @Test func aPartialExtractionSaysHowMuchWasKept() {
        let status = DocStatus.extractedPartly(
            ExtractTally(extracted: 1, failed: 1, notReached: 1))
        #expect(status.label == "Partly extracted: 1 of 3 files; 1 failed, 1 not reached.")
        #expect(
            status.spokenLabel == "Failed. Partly extracted: 1 of 3 files; 1 failed, 1 not reached."
        )
    }

    /// Skipped entries are named apart from failed ones.
    @Test func skippedAndFailedFilesAreNamedApart() {
        #expect(
            DocStatus.extractedPartly(ExtractTally(extracted: 2, skipped: 1)).label
                == "Partly extracted: 2 of 3 files; 1 skipped.")
        #expect(
            DocStatus.extractedPartly(ExtractTally(extracted: 1, failed: 2)).label
                == "Partly extracted: 1 of 3 files; 2 failed.")
    }

    /// Every row extracted, and the run still failed: an entry without a row may be what
    /// failed, so the line never says "all".
    @Test func everyRowExtractedButFailedDoesNotSayAll() {
        let line = DocStatus.extractedPartly(ExtractTally(extracted: 3)).label
        #expect(
            line
                == "Extracted 3 files, but the extraction ended with an error, so some of the archive may be missing."
        )
        #expect(!line.contains("all"))
    }
}
