import Foundation

/// Document-level status line shown at the bottom of a set window. Green on OK end-states,
/// otherwise primary/red. Maps the original's `DocStatus0..16`. (ARCHITECTURE.md §3.2)
public enum DocStatus: Sendable, Equatable {
    case waitingToStart  // DocStatus16
    /// The sandbox folder grant was declined (or never shown): nothing can run until the
    /// user grants access to the set's folder. A consent state, not a failure — the window
    /// shows a banner with a "Grant Folder Access…" button. (r/macapps report, 2026-07)
    case folderAccessNeeded
    /// The user cancelled the running operation (⌘., the Cancel button, or a dialog).
    case cancelled  // DocStatus3
    /// A create window with files staged but nothing written yet.
    case newParFileNeeded  // DocStatus10
    case checking  // DocStatus1/2
    case allFilesOK  // DocStatus5      (green)
    /// A rename-only repair: nothing was rebuilt, the files just got their roster names back.
    case allFilesOKWithRenames  // DocStatus6      (green)
    case repairing  // DocStatus2
    case restoredSuccessfully  // DocStatus7      (green)
    case restoredWithRenames  // DocStatus8      (green)
    /// Verify-only outcome: damage found and the recovery data suffices — awaiting consent.
    case repairNeeded  // DocStatus3
    case needMoreRecovery(blocks: Int)  // DocStatus4      (retryable; PAR2 counts blocks)
    /// PAR1 counts whole FILES, not blocks (each volume restores exactly one file).
    case needMoreFiles(count: Int)  // DocStatus4/4A   (retryable)
    /// Enough volumes exist but the spec's Vandermonde submatrix is singular for this damage
    /// combination — a PAR1 format flaw, structurally unrecoverable.
    case cannotRestore  // DocStatus4B
    case onlyNonRecoverableMissing  // DocStatus13
    case onlyNonRecoverableMissingWithRenames  // DocStatus14
    case notValid  // DocStatus9
    /// A readable, structurally valid PAR2 set whose stored checksums are shifted out of step
    /// by an empty member — the defect ModernPAR 1.0.1 and earlier wrote. Verifying it reports
    /// intact data as damaged and repairing against it overwrites that data, so the set is
    /// opened read-only and the window says to make it again. (`Par2EmptyFileDefect`)
    case unreliableChecksums
    case internalError  // DocStatus15
    // Archive extraction (ROADMAP Phase 4; the original's unrar progress-window states).
    case extracting
    case extractedSuccessfully  // (green)
    case extractionFailed
    /// The extraction failed after placing some of its files: the rows say which.
    case extractedPartly(ExtractTally)
    // Create (ROADMAP Phase 6; the original's create progress states).
    case creating
    case createdSuccessfully  // (green)
    case createFailed
    // Checksum files (SFV, MD5): verify only, nothing to repair with.
    /// Not every listed file matched its checksum. A failure: there is no recovery data.
    case checksumMismatch(ChecksumTally)
    /// The file opened as a checksum file holds no usable entry (or is too large).
    case notChecksumFile

    public var isGreenEndState: Bool {
        switch self {
        case .allFilesOK, .allFilesOKWithRenames, .restoredSuccessfully, .restoredWithRenames,
            .extractedSuccessfully, .createdSuccessfully:
            return true
        default:
            return false
        }
    }

    /// Terminal failure outcomes — what unattended operation surfaces as a user notification
    /// instead of a dialog (doc-01 §5.1 `UnattendedOperation`). Consent states like
    /// `repairNeeded` are not failures.
    public var isFailureEndState: Bool {
        switch self {
        case .notValid, .internalError, .extractionFailed, .extractedPartly, .createFailed,
            .needMoreRecovery, .needMoreFiles, .cannotRestore, .unreliableChecksums,
            .checksumMismatch, .notChecksumFile:
            return true
        default:
            return false
        }
    }

    /// A failed extraction that still placed some of its files.
    public var isPartialExtraction: Bool {
        if case .extractedPartly = self { return true }
        return false
    }
}

/// How much of an archive a failed extraction delivered, counted from its rows.
public struct ExtractTally: Sendable, Hashable {
    /// Rows extracted and placed.
    public let extracted: Int
    /// Every row the archive listed.
    public let total: Int

    public init(extracted: Int, total: Int) {
        self.extracted = extracted
        self.total = total
    }
}
