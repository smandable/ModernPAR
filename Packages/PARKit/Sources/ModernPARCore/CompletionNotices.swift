import Foundation

/// How one engine run ended, recorded by `OperationSession` in the same main-actor job that
/// bumps `runEnded` (or by `cancel()`). Parse-only opens and declined folder grants record
/// nothing, so they never notify.
public struct RunEnd: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case verifyRepair, extract, create }

    /// Increases with every recorded end, so a window acts on each end exactly once.
    public let sequence: Int
    public let kind: Kind
    /// The terminal document status.
    public let status: DocStatus
    /// The user (or a declined prompt) cancelled the run.
    public let wasCancelled: Bool
    /// A green, successful verify/repair: the session bumped `postProcessReady` for it, so
    /// the post-processing decision — not the run end — settles its notice.
    public let triggersPostProcess: Bool
    /// An extraction that failed on a wrong password: the window re-prompts and runs it
    /// again, so the pipeline is not over.
    public let willRetry: Bool

    public init(
        sequence: Int, kind: Kind, status: DocStatus, wasCancelled: Bool = false,
        triggersPostProcess: Bool = false, willRetry: Bool = false
    ) {
        self.sequence = sequence
        self.kind = kind
        self.status = status
        self.wasCancelled = wasCancelled
        self.triggersPostProcess = triggersPostProcess
        self.willRetry = willRetry
    }
}

/// One "operation finished" user notification: a short title, the set's name in the body,
/// and what "Show in Finder" reveals: `revealURL` (a file to select) when it still exists,
/// else `revealFolder` (the set's folder, opened). Both nil = no action.
public struct CompletionNotice: Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case allFilesOK
        case repairNeeded
        case repaired
        case repairNotPossible
        /// A checksum-file check found files that do not match; there is nothing to repair
        /// them with.
        case damaged
        /// A checksum-file check could not cover every file, though none it read was
        /// damaged or missing.
        case checkIncomplete
        case created
        case failed
    }

    public let outcome: Outcome
    public let title: String
    public let body: String
    public let revealURL: URL?
    public let revealFolder: URL?

    public init(
        outcome: Outcome, title: String, body: String, revealURL: URL?, revealFolder: URL? = nil
    ) {
        self.outcome = outcome
        self.title = title
        self.body = body
        self.revealURL = revealURL
        self.revealFolder = revealFolder
    }

    /// There is something for Show in Finder to show.
    public var canReveal: Bool { revealURL != nil || revealFolder != nil }
}

/// What the window knows about the document when a notice is decided.
public struct CompletionNoticeContext: Equatable, Sendable {
    /// The set's (or archive's, or new set's) file name, shown in the body.
    public var documentName: String
    /// What "Show in Finder" selects on a non-failure outcome: the set's `.par2` for a
    /// verify, the created `.par2` for a create — nil when it is already gone (a repair
    /// that moved the PAR files to the Trash), so the folder is shown instead.
    public var revealURL: URL?
    /// The set's folder: what Show in Finder opens when `revealURL` is gone.
    public var revealFolder: URL?
    /// `UnattendedOperation` is on: the set window already posts its own notification for
    /// every failure end state (`DocStatus.isFailureEndState`).
    public var unattended: Bool

    public init(
        documentName: String, revealURL: URL?, revealFolder: URL? = nil, unattended: Bool
    ) {
        self.documentName = documentName
        self.revealURL = revealURL
        self.revealFolder = revealFolder
        self.unattended = unattended
    }
}

/// Decides the ONE notification a verify, repair or create pipeline posts when it finishes,
/// per window. The rules:
///
/// - A cancelled run posts nothing.
/// - A green verify/repair waits for the post-processing decision: if it chains into an
///   extraction, that extraction's own notification ("Extraction finished", or "Extraction
///   failed" below) is the pipeline's one; otherwise the verify outcome posts then.
/// - An extraction that will be retried (wrong password) posts nothing yet.
/// - A chained extraction that fails posts "Extraction failed"; one that succeeds posts
///   nothing here, because the window's existing "Extraction finished" notification fires.
///   A standalone extraction (an opened archive) keeps the existing behaviour and is not
///   handled here.
/// - Under unattended operation the set window already posts a notification for every
///   failure end state, so verify and extraction failures post nothing here. The create
///   window has no unattended notification, so a failed create always posts.
///
/// Delivery (permission, banners while frontmost) is the UI's job and follows the existing
/// "Extraction finished" notification.
public struct CompletionNotices: Sendable {
    /// A green verify chained into an extraction; that extraction's end settles the pipeline.
    public private(set) var awaitingChainedExtraction = false
    private var lastSequence: Int?

    public init() {}

    /// Called when the session's `runEnded` changes. `end` is the session's `lastRunEnd`;
    /// an end already seen (or none) is ignored.
    public mutating func runEnded(_ end: RunEnd?, context: CompletionNoticeContext)
        -> CompletionNotice?
    {
        guard let end, end.sequence != lastSequence else { return nil }
        lastSequence = end.sequence
        if end.wasCancelled || end.status == .cancelled {
            awaitingChainedExtraction = false
            return nil
        }
        switch end.kind {
        case .verifyRepair:
            // A new verify starts a new pipeline: any earlier chain that never finished (a
            // declined grant, say) is over.
            awaitingChainedExtraction = false
            if end.triggersPostProcess { return nil }  // `postProcessResolved` decides
            return Self.verifyNotice(status: end.status, context: context)
        case .create:
            return Self.createNotice(status: end.status, context: context)
        case .extract:
            guard awaitingChainedExtraction, !end.willRetry else { return nil }
            awaitingChainedExtraction = false
            guard end.status.isFailureEndState, !context.unattended else { return nil }
            let body: String
            if case .extractedPartly(let tally) = end.status {
                body =
                    tally.extracted == tally.total
                    ? "“\(context.documentName)” was extracted, but the extraction ended with an error, so some of it may be missing."
                    : "“\(context.documentName)” was only partly extracted."
            } else {
                body = "“\(context.documentName)” could not be extracted."
            }
            return CompletionNotice(
                outcome: .failed, title: "Extraction failed", body: body, revealURL: nil)
        }
    }

    /// Called once the window has handled a green verify/repair's post-processing trigger
    /// (`postProcessReady`), with the same `lastRunEnd`. `chainedIntoExtraction` = the
    /// automatic post-process started an extraction run. SwiftUI may run this before or
    /// after `runEnded` for the same end; either way the end is settled once.
    public mutating func postProcessResolved(
        _ end: RunEnd?, chainedIntoExtraction: Bool, context: CompletionNoticeContext
    ) -> CompletionNotice? {
        guard let end, end.kind == .verifyRepair, !end.wasCancelled else { return nil }
        lastSequence = end.sequence
        if chainedIntoExtraction {
            awaitingChainedExtraction = true
            return nil
        }
        awaitingChainedExtraction = false
        return Self.verifyNotice(status: end.status, context: context)
    }

    // MARK: - Outcome → notice

    static func verifyNotice(status: DocStatus, context: CompletionNoticeContext)
        -> CompletionNotice?
    {
        let name = "“\(context.documentName)”"
        func notice(_ outcome: CompletionNotice.Outcome, _ title: String, _ body: String)
            -> CompletionNotice
        {
            CompletionNotice(
                outcome: outcome, title: title, body: body,
                revealURL: outcome == .failed ? nil : context.revealURL,
                revealFolder: outcome == .failed ? nil : context.revealFolder)
        }
        if status.isFailureEndState, context.unattended { return nil }
        switch status {
        case .allFilesOK:
            return notice(.allFilesOK, "All files are correct", "\(name) verified with no damage.")
        case .allFilesOKWithRenames:
            return notice(
                .allFilesOK, "All files are correct",
                "\(name) verified with no damage; misnamed files got their names back.")
        case .restoredSuccessfully:
            return notice(.repaired, "Repair complete", "\(name) was repaired.")
        case .restoredWithRenames:
            return notice(
                .repaired, "Repair complete",
                "\(name) was repaired, and misnamed files got their names back.")
        case .repairNeeded:
            return notice(
                .repairNeeded, "Repair needed",
                "\(name) is damaged. There is enough recovery data to repair it.")
        case .needMoreRecovery(let blocks):
            return notice(
                .repairNotPossible, "Repair not possible",
                "\(name) needs \(blocks.formatted()) more recovery block\(blocks == 1 ? "" : "s").")
        case .needMoreFiles(let count):
            return notice(
                .repairNotPossible, "Repair not possible",
                "\(name) needs \(count.formatted()) more recovery file\(count == 1 ? "" : "s").")
        case .cannotRestore:
            return notice(
                .repairNotPossible, "Repair not possible",
                "\(name) cannot be repaired from these recovery files.")
        case .onlyNonRecoverableMissing, .onlyNonRecoverableMissingWithRenames:
            return notice(
                .repairNotPossible, "Repair not possible",
                "\(name): only files without recovery data are missing.")
        case .checksumMismatch(let tally) where tally.hasMismatch:
            return notice(.damaged, "Files do not match", "\(name): \(tally.summary).")
        case .checksumMismatch(let tally):
            return notice(
                .checkIncomplete, "Not every file was checked", "\(name): \(tally.summary).")
        case .notValid, .internalError, .unreliableChecksums, .notChecksumFile:
            return notice(.failed, "Verify failed", "\(name) could not be verified.")
        default:
            return nil
        }
    }

    static func createNotice(status: DocStatus, context: CompletionNoticeContext)
        -> CompletionNotice?
    {
        switch status {
        case .createdSuccessfully:
            return CompletionNotice(
                outcome: .created, title: "PAR set created",
                body: "“\(context.documentName)” is ready.", revealURL: context.revealURL,
                revealFolder: context.revealFolder)
        case .createFailed, .notValid, .internalError:
            return CompletionNotice(
                outcome: .failed, title: "Could not create the PAR set",
                body: "“\(context.documentName)” was not created.", revealURL: nil)
        default:
            return nil
        }
    }
}

/// What "Show in Finder" on a run-finished notification does, decided when the notice is
/// posted and again when it is clicked (possibly hours later): select the file if it still
/// exists inside the set's folder, else open that folder, else nothing is left to show.
/// Never anything outside the set's folder.
public enum RevealAction: Equatable, Sendable {
    case selectFile(URL)
    case openFolder(URL)
    case nothing

    public static func choose(file: URL?, folder: URL?, exists: (URL) -> Bool) -> RevealAction {
        if let file, exists(file), folder.map({ isInside(file, folder: $0) }) ?? true {
            return .selectFile(file)
        }
        if let folder, exists(folder) { return .openFolder(folder) }
        return .nothing
    }

    static func isInside(_ file: URL, folder: URL) -> Bool {
        let parts = file.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let base = folder.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        return parts.count > base.count && Array(parts.prefix(base.count)) == base
    }
}

/// How a notification shows while ModernPAR is the active app. A run-finished notice goes
/// quietly to Notification Center then: the user is watching the window, which already
/// shows (and announces to VoiceOver) the outcome. When ModernPAR is in the background, and
/// for every other notification ("Extraction finished", unattended failures), banner and
/// sound as always.
public enum NoticePresentation: Equatable, Sendable {
    case bannerAndSound
    case listOnly

    public static func choose(isRunFinished: Bool, appIsActive: Bool) -> NoticePresentation {
        isRunFinished && appIsActive ? .listOnly : .bannerAndSound
    }
}
