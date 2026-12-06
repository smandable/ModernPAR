import Foundation

/// The single event stream that every engine emits — the embedded PAR2 engine, the helper-process
/// fallback, and the native PAR1 engine — so the UI is engine-agnostic. (ARCHITECTURE.md §4.1)
public enum EngineEvent: Sendable {
    case scanningStarted(totalFiles: Int)
    /// The file roster for this set. Emitted by the native parser (the source of truth) before
    /// verification, so the UI can paint the status grid immediately. (ARCHITECTURE.md §1.3)
    case filesDiscovered([FileEntry])
    case fileStatusChanged(id: UUID, status: FileStatus)
    /// Recovery blocks a damaged or missing file needs — the file table's "Blocks needed"
    /// column. Engines emit it with the set-level verdict, AFTER the file's final
    /// damaged/missing status: the session keeps a count only on a row in one of those
    /// states, and clears it when the row leaves them (e.g. recovered).
    case fileBlocksNeeded(id: UUID, blocks: Int)
    case overallProgress(fraction: Double)  // 0...1
    case logLine(String)  // raw helper output → "Show par Output" pane
    case docStatusChanged(DocStatus)
    /// Extraction placed its output at this URL — feeds the session's `placedURL`, which powers
    /// the completion notification's "Show in Finder". (ROADMAP Phase 4)
    case extractionPlaced(URL)
    /// The set as the engine read it for this run carries the empty-file checksum defect,
    /// though it may not have when the window opened: the window then treats the set as it
    /// does a set found defective at open (banner, no Repair).
    case emptyFileDefectFound(Par2EmptyFileDefect)
    case finished(Result<OperationSummary, EngineError>)
}

public struct OperationSummary: Sendable, Equatable {
    public var repaired: Int
    public var stillMissing: Int
    /// Extraction only: every entry of the archive was extracted and placed — nothing was
    /// skipped (unsafe links, unsupported entries), nothing failed, and there was something to
    /// place. A run can end `.extractedSuccessfully` without this (the volumes are then kept
    /// so the rest can be extracted elsewhere), and `AutoDeletePnn` must not sweep the PAR set
    /// protecting those volumes. False unless an extractor says otherwise.
    public var payloadFullyDelivered: Bool
    public init(repaired: Int = 0, stillMissing: Int = 0, payloadFullyDelivered: Bool = false) {
        self.repaired = repaired
        self.stillMissing = stillMissing
        self.payloadFullyDelivered = payloadFullyDelivered
    }
}

public enum EngineError: Error, Sendable, Equatable {
    case notImplemented
    case launchFailed(String)
    case cancelled
    case engine(code: Int32, message: String)
    // Archive extraction (ROADMAP Phase 4). Distinct cases because the UI reacts to each
    // differently: re-prompt for a password, or name the missing volume.
    case passwordNeeded
    case badPassword
    case volumeMissing(String)
}
