import Foundation

public enum ParKind: Sendable, Equatable {
    case par1
    case par2
}

/// Immutable, parser-derived description of a PAR set. Produced by the native read-only parser in
/// Phase 1; the turbo engine (embedded or helper) is only the *actuator* and never the source of
/// truth. (ARCHITECTURE.md §1.3, §3.1)
public struct ParSet: Identifiable, Sendable {
    public let id: UUID
    public let kind: ParKind
    /// PAR2 slice size in bytes (a multiple of 4); 0 for PAR1.
    public let sliceSizeBytes: UInt64
    /// Number of source blocks; ≤ 32 768 for PAR2 (the GF(2¹⁶) limit).
    public let sourceBlockCount: Int
    public let recoveryBlocksAvailable: Int
    public let files: [FileEntry]
    /// The PAR files the parser read for this set: the `.par2` files that contributed packets,
    /// or the PAR1 file that was opened. A sandboxed open often cannot list the folder yet,
    /// so this can be just the anchor — `AutoDeletePnn` also looks for the set's other files
    /// on disk by `setIdentifier` (`ParSetMembers`). (doc-01 §5.1; ROADMAP Phase 7)
    public let parFiles: [URL]
    /// What every file of this set carries in its header: the PAR2 Recovery Set ID, or the
    /// PAR1 set hash. Nil when unknown (sets built by hand, e.g. previews).
    public let setIdentifier: MD5Digest?
    /// Non-nil when the parser recognized a PAR2 set carrying the empty-file checksum defect
    /// ModernPAR 1.0.1 and earlier wrote. Such a set reports intact data as damaged, so no
    /// operation may repair against it. Always nil for PAR1, which has no slice checksums.
    public let emptyFileDefect: Par2EmptyFileDefect?

    public init(
        id: UUID = UUID(),
        kind: ParKind,
        sliceSizeBytes: UInt64 = 0,
        sourceBlockCount: Int = 0,
        recoveryBlocksAvailable: Int = 0,
        files: [FileEntry] = [],
        parFiles: [URL] = [],
        setIdentifier: MD5Digest? = nil,
        emptyFileDefect: Par2EmptyFileDefect? = nil
    ) {
        self.id = id
        self.kind = kind
        self.sliceSizeBytes = sliceSizeBytes
        self.sourceBlockCount = sourceBlockCount
        self.recoveryBlocksAvailable = recoveryBlocksAvailable
        self.files = files
        self.parFiles = parFiles
        self.setIdentifier = setIdentifier
        self.emptyFileDefect = emptyFileDefect
    }
}
