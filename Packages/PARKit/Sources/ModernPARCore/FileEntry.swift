import Foundation

/// One row in the file table. Equatable + stable id so SwiftUI's `Table` can diff cheaply at the
/// PAR2 limit of 32 768 rows. (ARCHITECTURE.md §3.2)
///
/// In Phase 1 the `id` becomes the real PAR2 File ID
/// (`MD5(MD5-of-first-16k ‖ length ‖ name)`), which is name-dependent.
public struct FileEntry: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public var sizeBytes: UInt64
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
        sizeBytes: UInt64 = 0,
        status: FileStatus = .pending,
        blocksNeeded: Int = 0,
        diskName: String? = nil
    ) {
        self.id = id
        self.name = name
        self.sizeBytes = sizeBytes
        self.status = status
        self.blocksNeeded = blocksNeeded
        self.diskName = diskName
    }

    /// The name of the file this row stands for in the set's folder.
    public var nameOnDisk: String { diskName ?? name }
}
