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
    /// Whether `recoveryBlocksAvailable` counts the whole set. False when the set was read
    /// before its folder could be listed — a sandboxed open of one `.par2` reaches only that
    /// file, so the recovery volumes beside it were not seen and the count is not a figure to
    /// show. A set that truly has no recovery blocks reads 0 with this true.
    public let recoveryCountKnown: Bool
    public let files: [FileEntry]
    /// The PAR files the parser read for this set: the `.par2` files that contributed packets,
    /// or the PAR1 file that was opened. A sandboxed open often cannot list the folder yet,
    /// so this can be just the anchor — `AutoDeletePnn` also looks for the set's other files
    /// on disk by `setIdentifier` (`ParSetMembers`). (doc-01 §5.1; ROADMAP Phase 7)
    public let parFiles: [URL]
    /// What every file of this set carries in its header: the PAR2 Recovery Set ID, or the
    /// PAR1 set hash. Nil when unknown (sets built by hand, e.g. previews).
    public let setIdentifier: MD5Digest?
    /// Whether the parser recomputed `setIdentifier` from the set's own contents (PAR2: the
    /// MD5 of the Main packet body; PAR1: the MD5 of the in-set file hashes). Only a verified
    /// id may be used to claim files the parser did not read — anyone can WRITE a header.
    public let setIdentifierVerified: Bool
    /// The set's base name from the file that was opened (`name` for `name.par2`,
    /// `name.vol3+4.par2`, `name.par`, `name.p01`). Sibling files must share it to count as
    /// members: two PAR1 sets over identical files share a set hash.
    public let baseName: String?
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
        recoveryCountKnown: Bool = true,
        files: [FileEntry] = [],
        parFiles: [URL] = [],
        setIdentifier: MD5Digest? = nil,
        setIdentifierVerified: Bool = false,
        baseName: String? = nil,
        emptyFileDefect: Par2EmptyFileDefect? = nil
    ) {
        self.id = id
        self.kind = kind
        self.sliceSizeBytes = sliceSizeBytes
        self.sourceBlockCount = sourceBlockCount
        self.recoveryBlocksAvailable = recoveryBlocksAvailable
        self.recoveryCountKnown = recoveryCountKnown
        self.files = files
        self.parFiles = parFiles
        self.setIdentifier = setIdentifier
        self.setIdentifierVerified = setIdentifierVerified
        self.baseName = baseName
        self.emptyFileDefect = emptyFileDefect
    }

    /// This set, flagged with a defect found after it was read.
    public func with(emptyFileDefect defect: Par2EmptyFileDefect) -> ParSet {
        ParSet(
            id: id, kind: kind, sliceSizeBytes: sliceSizeBytes,
            sourceBlockCount: sourceBlockCount, recoveryBlocksAvailable: recoveryBlocksAvailable,
            recoveryCountKnown: recoveryCountKnown, files: files, parFiles: parFiles,
            setIdentifier: setIdentifier, setIdentifierVerified: setIdentifierVerified,
            baseName: baseName, emptyFileDefect: defect)
    }

    /// This set, marked as read with or without its folder in reach.
    public func with(recoveryCountKnown known: Bool) -> ParSet {
        ParSet(
            id: id, kind: kind, sliceSizeBytes: sliceSizeBytes,
            sourceBlockCount: sourceBlockCount, recoveryBlocksAvailable: recoveryBlocksAvailable,
            recoveryCountKnown: known, files: files, parFiles: parFiles,
            setIdentifier: setIdentifier, setIdentifierVerified: setIdentifierVerified,
            baseName: baseName, emptyFileDefect: emptyFileDefect)
    }

    /// This set with the facts of `newer`, the same set read again once its folder could be
    /// listed: its block counts, files and PAR files. It keeps its identity, and a defect
    /// already found stays found.
    public func refreshed(from newer: ParSet) -> ParSet {
        ParSet(
            id: id, kind: kind, sliceSizeBytes: newer.sliceSizeBytes,
            sourceBlockCount: newer.sourceBlockCount,
            recoveryBlocksAvailable: newer.recoveryBlocksAvailable,
            recoveryCountKnown: newer.recoveryCountKnown, files: newer.files,
            parFiles: newer.parFiles, setIdentifier: newer.setIdentifier,
            setIdentifierVerified: newer.setIdentifierVerified, baseName: baseName,
            emptyFileDefect: emptyFileDefect ?? newer.emptyFileDefect)
    }
}
