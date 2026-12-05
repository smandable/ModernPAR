import Foundation

/// The archive-extraction seam. Concrete extractors (`RARExtractor`, `ZipExtractor`,
/// `SevenZipExtractor`) live inside `ArchiveKit` (Phase 4 on), where the C++ interop is
/// quarantined; Core/UI only ever see this protocol so they stay C++-free despite the `.Cxx` interop flag's propagation (Swift #66156).
/// (ARCHITECTURE.md §2, §6)
public protocol ArchiveExtractor: Sendable {
    func extract(
        _ archive: SessionRoute,
        options: ExtractOptions,
        password: any PasswordProvider,
        conflicts: any ConflictResolver
    ) -> AsyncStream<EngineEvent>
}

/// Everything a single extraction run needs from the preferences, captured BY VALUE on the
/// main actor when the run starts — the engine never reads settings off-main. Defaults here
/// are the safe engine-level defaults; the UI overlays the user's persisted choices.
/// (ROADMAP Phase 7)
public struct ExtractOptions: Sendable {
    public var destination: ExtractDestination
    /// Keep files that fail their checksum instead of deleting them (doc-01 §5.4).
    public var keepBrokenFiles: Bool
    /// What happens to the archive's volumes after a SUCCESSFUL extraction. Applies to the
    /// RAR volume set (the original's Unrar-tab semantics); zip and 7z archives (7z splits
    /// included) are never touched.
    public var segmentDisposal: SegmentDisposal
    /// How legacy (pre-RAR5) entry names that are not valid UTF-8 are decoded.
    public var filenameEncoding: FilenameEncodingPreference
    /// Consulted when `filenameEncoding` is `.automatic` and names need a non-UTF-8 decode;
    /// nil falls back to lossy UTF-8.
    public var encodingPicker: (any FilenameEncodingPicker)?
    /// The run's point of no return, shared with whoever may cancel it (the session). nil:
    /// the extractor makes its own, cancelled only when its event stream is dropped.
    public var commitGate: ExtractCommitGate?

    public init(
        destination: ExtractDestination = .besideArchive,
        keepBrokenFiles: Bool = false,
        segmentDisposal: SegmentDisposal = .leave,
        filenameEncoding: FilenameEncodingPreference = .automatic,
        encodingPicker: (any FilenameEncodingPicker)? = nil
    ) {
        self.destination = destination
        self.keepBrokenFiles = keepBrokenFiles
        self.segmentDisposal = segmentDisposal
        self.filenameEncoding = filenameEncoding
        self.encodingPicker = encodingPicker
    }
}

/// One extraction run's point of no return: the moment, after every prompt, just before the
/// extracted output starts changing the user's folder. The extractor asks to `commit()` there;
/// the session's Cancel asks to `cancel()`. Whichever comes first wins, decided under one lock:
/// a cancel that wins means nothing is placed; a cancel that loses means the output is already
/// being moved into place and the run finishes as it would have without it.
public final class ExtractCommitGate: @unchecked Sendable {
    /// Where `commit()` calls a test hold (see `init(hold:)`).
    public enum Moment: Sendable { case aboutToCommit, committed }

    private enum State { case open, cancelled, committed }
    private let lock = NSLock()
    private var state = State.open
    private let hold: (@Sendable (Moment) -> Void)?

    public init() { hold = nil }

    /// For tests: `hold` runs on the extractor's thread just before it asks to commit and just
    /// after a commit succeeds, and may block there so a test can cancel on either side.
    public init(hold: @escaping @Sendable (Moment) -> Void) { self.hold = hold }

    /// Cancels unless the run already committed. Returns whether the run is cancelled: true if
    /// this (or an earlier) cancel won and nothing will be placed; false if it came too late.
    @discardableResult
    public func cancel() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if state == .open { state = .cancelled }
        return state == .cancelled
    }

    /// The extractor's side: true = go ahead and place the output (no cancel can stop it now);
    /// false = the run was cancelled first.
    public func commit() -> Bool {
        hold?(.aboutToCommit)
        lock.lock()
        if state == .open { state = .committed }
        let committed = state == .committed
        lock.unlock()
        if committed { hold?(.committed) }
        return committed
    }

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return state == .cancelled
    }
}

/// How legacy RAR entry names are decoded when they are not valid UTF-8 (doc-01 §3.7;
/// the original's `PrefFilenameEncoding`). RAR5 names are always UTF-8.
public enum FilenameEncodingPreference: Sendable, Equatable {
    /// UTF-8; when names fail to decode, consult the run's `FilenameEncodingPicker`.
    case automatic
    /// Always decode non-UTF-8 names with this IANA charset (e.g. "windows-1251").
    case fixed(ianaName: String)
}

/// One candidate interpretation offered by the encoding-selection prompt: the charset and a
/// preview of an affected file name decoded with it (the original's EncodingSelection table).
public struct FilenameEncodingCandidate: Sendable, Equatable {
    public let ianaName: String
    public let localizedName: String
    public let preview: String

    public init(ianaName: String, localizedName: String, preview: String) {
        self.ianaName = ianaName
        self.localizedName = localizedName
        self.preview = preview
    }
}

/// The UI's encoding-selection sheet ("Some file names contain special characters…").
/// Returns the chosen candidate's IANA name, or nil to fall back to lossy UTF-8.
public protocol FilenameEncodingPicker: Sendable {
    func chooseEncoding(candidates: [FilenameEncodingCandidate]) async -> String?
}

/// "Prompt once, reuse for the whole archive." The UI supplies cached/typed passwords on demand,
/// matching UnRAR's `UCM_NEEDPASSWORDW` callback. (ARCHITECTURE.md §6)
public protocol PasswordProvider: Sendable {
    func password(forVolume name: String) async -> String?
}

/// Decides what happens when extraction output would land on an existing item. The UI's resolver
/// presents the ask-dialog (or auto-answers from the preference); returning `.ask` or `.cancel`
/// cancels the placement. (ROADMAP Phase 4 "destination-conflict policy")
public protocol ConflictResolver: Sendable {
    func resolve(conflictAt url: URL) async -> ConflictPolicy
}

public enum ExtractDestination: Sendable {
    case besideArchive  // default
    case ask  // prompt for a folder
    case fixed(bookmark: Data)  // a configured fixed destination folder
}

/// What to do when an item to be extracted already exists on disk. The raw values persist the
/// "default answer" preference (`existingUnrarDestinationAction`, doc-01 §5.4).
/// `.overwriteAll` is a per-run ANSWER only (the dialog's "Overwrite All" — the broker
/// remembers it for the rest of the run); it is never offered as a stored default.
public enum ConflictPolicy: String, Sendable {
    case ask
    case overwrite
    case overwriteAll
    case keepBoth
    case cancel
}
