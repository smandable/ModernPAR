import Foundation

/// One row in the file table. Equatable + stable id so SwiftUI's `Table` can diff cheaply at the
/// PAR2 limit of 32 768 rows. (ARCHITECTURE.md §3.2)
///
/// In Phase 1 the `id` becomes the real PAR2 File ID
/// (`MD5(MD5-of-first-16k ‖ length ‖ name)`), which is name-dependent.
public struct FileEntry: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    /// 0 when the size is not known; `sizeIsKnown` tells that apart from an empty file.
    public var sizeBytes: UInt64
    /// False for a row whose size nobody has seen: a checksum list's entry before the check
    /// looks it up, or one the check could not find. The Size column shows a dash for it.
    public var sizeIsKnown: Bool
    public var status: FileStatus
    /// Recovery blocks still needed to repair this file (the "Blocks needed" column). Set from
    /// the engine's verify verdict for damaged/missing files; 0 means none — every other
    /// status, including a file repaired this run.
    public var blocksNeeded: Int
    /// The file's name in the set's folder when that differs from `name`: a PAR2 member's
    /// Description-packet name after the engine's par2→local translation, which is the file
    /// the engine verified — `name` shows the Unicode companion name when there is one, and a
    /// crafted set can make that name another file. nil means `name`.
    public var diskName: String?

    public init(
        id: UUID = UUID(),
        name: String,
        sizeBytes: UInt64? = nil,
        status: FileStatus = .pending,
        blocksNeeded: Int = 0,
        diskName: String? = nil
    ) {
        self.id = id
        self.name = name
        self.sizeBytes = sizeBytes ?? 0
        self.sizeIsKnown = sizeBytes != nil
        self.status = status
        self.blocksNeeded = blocksNeeded
        self.diskName = diskName
    }

    /// The name of the file this row stands for in the set's folder.
    public var nameOnDisk: String { diskName ?? name }

    /// The Size column's text: the size, or a dash when it is not known (an empty file
    /// still shows its size).
    public var sizeText: String {
        sizeIsKnown ? sizeBytes.formatted(.byteCount(style: .file)) : "—"
    }
}
