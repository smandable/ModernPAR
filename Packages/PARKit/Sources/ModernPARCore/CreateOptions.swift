import Foundation

/// The user-facing PAR2 create knobs (doc-02 recommended surfacing only redundancy, block size
/// and the file scheme; the recovery file count, par2's `-n`, joined them for GitHub issue #2).
/// `-c/-f/-m` stay internal. (ROADMAP Phase 6)
public struct CreateOptions: Sendable, Equatable, Codable {
    /// How the recovery block size is chosen.
    public enum BlockSize: Sendable, Equatable, Codable {
        case automatic
        /// Manual size in KILOBYTES (the original's field; bytes = kb * 1024). 1…419430.
        case kilobytes(Int)
    }

    /// Recovery-file sizing (`-l` limit-to-largest vs `-u` uniform). doc-02; the original's
    /// "Limit file size to largest data file" vs "Uniform".
    public enum FileScheme: Sendable, Equatable, Codable {
        case limitToLargest
        case uniform
    }

    /// Recovery as a percentage of the source data. 1…100. (`-r`)
    public var redundancyPercent: Int
    public var blockSize: BlockSize
    public var fileScheme: FileScheme
    /// How many recovery files to write (par2's `-n`); nil = automatic. A per-set choice made
    /// in the build window, never a saved default. As with `-n`, a chosen count shares the
    /// recovery blocks out evenly, so it overrides `fileScheme` — par2 refuses `-n` with `-l`,
    /// and the engine would silently ignore the count under the limited scheme. `fileScheme`
    /// is kept as it is, so going back to automatic restores it.
    public var recoveryFileCount: Int?

    public init(
        redundancyPercent: Int = 10,
        blockSize: BlockSize = .automatic,
        fileScheme: FileScheme = .limitToLargest,
        recoveryFileCount: Int? = nil
    ) {
        self.redundancyPercent = redundancyPercent
        self.blockSize = blockSize
        self.fileScheme = fileScheme
        self.recoveryFileCount = recoveryFileCount
    }

    /// The scheme the engine is actually run with: uniform whenever a count is chosen.
    public var effectiveFileScheme: FileScheme {
        recoveryFileCount == nil ? fileScheme : .uniform
    }

    /// The engine's name for `effectiveFileScheme`.
    public var engineScheme: RecoveryFileLayout.Scheme {
        switch effectiveFileScheme {
        case .limitToLargest: return .limited
        case .uniform: return .uniform
        }
    }

    // The original's validation bounds (doc-01 §4/§5; reproduced messages).
    public static let redundancyRange = 1...100
    public static let blockSizeKilobytesRange = 1...419_430
    /// The smallest explicit recovery file count; the largest is the set's recovery block
    /// count (each file needs at least one block).
    public static let minimumRecoveryFileCount = 1
    /// PAR2 caps the source block count at 32768 and the recovery block count at 65535.
    public static let maxSourceBlocks = 32_768
    public static let maxRecoveryBlocks = 65_535

    /// Validates the options against a concrete file set; returns user-facing error messages
    /// (empty = valid). Mirrors the originals' wording. (ROADMAP Phase 6 exit criterion)
    public func validationErrors(fileSizes: [UInt64]) -> [String] {
        var errors: [String] = []
        if !Self.redundancyRange.contains(redundancyPercent) {
            errors.append("Redundancy must be between 1 and 100 percent.")
        }
        if case .kilobytes(let kb) = blockSize, !Self.blockSizeKilobytesRange.contains(kb) {
            errors.append("Block size must be between 1 and 419430 KB.")
        }
        if fileSizes.isEmpty || fileSizes.allSatisfy({ $0 == 0 }) {
            errors.append("Add at least one non-empty file to protect.")
        }
        if let count = recoveryFileCount {
            if count < Self.minimumRecoveryFileCount {
                errors.append("The number of recovery files must be at least 1.")
            } else if !fileSizes.isEmpty, !fileSizes.allSatisfy({ $0 == 0 }) {
                let blocks = recoveryBlockCount(fileSizes: fileSizes)
                if blocks > 0, count > blocks {
                    errors.append(
                        blocks == 1
                            ? "These settings make only 1 recovery block, so there can be only 1 recovery file. Choose 1, or raise the redundancy."
                            : "These settings make only \(blocks) recovery blocks, so there can be at most \(blocks) recovery files. Choose fewer files, or raise the redundancy."
                    )
                }
            }
        }
        // The source-block ceiling is checked against the EFFECTIVE block size in ALL modes
        // (effectiveBlockSize already raises an automatic or manual size to fit), so the error
        // and the window's preview never contradict each other. It can still be unfittable
        // when the set has more than 32768 separate files — no block size coalesces a file
        // below one block. (Phase 6 review)
        if !fileSizes.isEmpty, !fileSizes.allSatisfy({ $0 == 0 }) {
            let blocks = RecoveryMath.sourceBlockCount(
                fileSizes: fileSizes, blockSize: effectiveBlockSize(fileSizes: fileSizes))
            if blocks > Self.maxSourceBlocks {
                let fileCount = fileSizes.filter { $0 > 0 }.count
                errors.append(
                    fileCount > Self.maxSourceBlocks
                        ? "A PAR2 set covers at most \(Self.maxSourceBlocks) blocks, but this set has \(fileCount) files (each needs its own block). Protect fewer files per set."
                        : "This block size makes \(blocks) blocks — PAR2 allows at most \(Self.maxSourceBlocks). Use a larger block size."
                )
            }
        }
        return errors
    }

    /// The recovery block count these options produce for a concrete file set — the same
    /// figure the create path hands the engine.
    public func recoveryBlockCount(fileSizes: [UInt64]) -> Int {
        let sourceBlocks = RecoveryMath.sourceBlockCount(
            fileSizes: fileSizes, blockSize: effectiveBlockSize(fileSizes: fileSizes))
        return RecoveryMath.recoveryBlockCount(
            sourceBlocks: sourceBlocks, redundancyPercent: redundancyPercent)
    }

    /// The recovery files a create with these options writes for `files` — the members the
    /// engine will be given, so empty files already left out. `fileSizes` for the block size
    /// is taken from the same list.
    public func recoveryLayout(files: [RecoveryFileLayout.SourceFile])
        -> Result<RecoveryFileLayout, RecoveryFileLayout.Problem>
    {
        let sizes = files.map(\.size)
        return RecoveryFileLayout.plan(
            files: files, blockSize: effectiveBlockSize(fileSizes: sizes),
            recoveryBlockCount: recoveryBlockCount(fileSizes: sizes), scheme: engineScheme,
            fileCount: recoveryFileCount)
    }

    /// Resolves the effective block size in bytes for a concrete file set: automatic derives a
    /// size targeting a healthy block count and, like a manual size, is raised until the source
    /// block count fits PAR2's 32768 ceiling. Always a positive multiple of 4.
    public func effectiveBlockSize(fileSizes: [UInt64]) -> UInt64 {
        let base: UInt64
        switch blockSize {
        case .automatic:
            base = RecoveryMath.automaticBlockSize(totalBytes: fileSizes.reduce(0, +))
        case .kilobytes(let kb):
            base = UInt64(max(1, kb)) * 1024
        }
        return RecoveryMath.blockSizeFitting(
            fileSizes: fileSizes, preferred: base, maxSourceBlocks: Self.maxSourceBlocks)
    }
}

/// A fully-specified create operation: the output `.par2` and the source files, plus the
/// chosen options. Every PAR2 source file lies under the output's folder (the set's root) and
/// is recorded by its path relative to it; a PAR1 set's files are all in that one folder. `folderBookmark` is the security-scoped grant for writing
/// the recovery files. (ROADMAP Phase 6)
public struct CreateRequest: Sendable {
    public var parFile: URL
    public var files: [URL]
    public var options: CreateOptions
    public var folderBookmark: Data?
    /// Set for a PAR1 create (the number of `.pNN` volumes, 0–99); nil = PAR2.
    /// (ROADMAP Phase 8 — PAR1 authoring rides the native RS code.)
    public var par1VolumeCount: Int?
    /// The user's Cancel, passed to the creator without ending its event stream, so a create
    /// that had already finished when Cancel arrived can still say so. Set by the session.
    public var cancel: CreateCancel?

    public init(
        parFile: URL, files: [URL], options: CreateOptions, folderBookmark: Data? = nil,
        par1VolumeCount: Int? = nil
    ) {
        self.parFile = parFile
        self.files = files
        self.options = options
        self.folderBookmark = folderBookmark
        self.par1VolumeCount = par1VolumeCount
    }
}

extension CreateRequest {
    /// How the create path sizes a source file — the way the engine's
    /// `DiskFile::GetFileSize` does: POSIX `stat()`, which follows symlinks and reads the file
    /// system NOW. (URL resource values are cached per URL instance — the build window read
    /// these same instances when the files were added, so a file still being written would
    /// keep its old size — and they report a symlink's own size.) A file that isn't a regular
    /// file counts as 0 bytes, as it does for the engine. nil when `stat()` fails (a missing
    /// file or a dangling link): never 0, which would silently leave the file out of the set.
    public static func sourceFileSize(of url: URL) -> UInt64? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return 0 }
        return UInt64(info.st_size)
    }

    /// A source file's name for notes and log lines: control characters (a custom folder
    /// icon's file is named "Icon\r") become %XX, the way the engine prints such names, so a
    /// name can never break a message across lines.
    public static func displayName(of url: URL) -> String {
        displayName(url.lastPathComponent)
    }

    /// `displayName(of:)` for a name or relative path already in hand.
    public static func displayName(_ text: String) -> String {
        var name = ""
        for scalar in text.unicodeScalars {
            if scalar.value < 32 {
                name += String(format: "%%%02X", scalar.value)
            } else {
                name.unicodeScalars.append(scalar)
            }
        }
        return name
    }
}

/// Cancel for one create. The creator registers what stopping means (`onCancel`); the session
/// presses it and keeps reading the run's events, which end either cancelled or, when the set
/// was already complete, created.
public final class CreateCancel: @unchecked Sendable {
    private let lock = NSLock()
    private var pressed = false
    private var actions: [@Sendable () -> Void] = []
    private var heeded = false

    public init() {}

    /// Whether a creator registered for it: one that did not cannot be stopped this way.
    public var isHeeded: Bool {
        lock.lock()
        defer { lock.unlock() }
        return heeded
    }

    public var isPressed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pressed
    }

    /// The creator: `action` runs when Cancel is pressed, at once if it already was.
    public func onCancel(_ action: @escaping @Sendable () -> Void) {
        lock.lock()
        heeded = true
        let now = pressed
        if !now { actions.append(action) }
        lock.unlock()
        if now { action() }
    }

    public func press() {
        lock.lock()
        let run = pressed ? [] : actions
        pressed = true
        actions = []
        lock.unlock()
        for action in run { action() }
    }
}

/// Authoring side of the engine seam: produces a recovery set, streaming the same
/// `EngineEvent`s as verify/repair so the window renders create with identical machinery.
/// The concrete (`EmbeddedEngine`) lives in Par2Kit and is injected, keeping Core C++-free.
/// (ARCHITECTURE.md §1.5, §6; ROADMAP Phase 6)
public protocol Par2Creator: Sendable {
    func create(_ request: CreateRequest) -> AsyncStream<EngineEvent>
}
