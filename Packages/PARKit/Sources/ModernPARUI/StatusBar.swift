import Accessibility
import ModernPARCore
import SwiftUI

/// Bottom status line — a green check mark beside it on an OK end-state — plus the progress
/// indicator and Cancel button (Cmd-.). Reproduces the original's status area.
/// (ARCHITECTURE.md §7.2)
public struct StatusBar: View {
    let docStatus: DocStatus
    let progress: Double
    let isBusy: Bool
    /// The run just failed on a wrong password and the window is about to ask again: the
    /// failure is not announced, the new prompt speaks for itself.
    let retryingPassword: Bool
    /// The run ended because the user declined the password prompt: their own cancel, not
    /// a failure, so it is not announced.
    let declinedPrompt: Bool
    /// Changes whenever the window's pipeline ends (the session's `runEnded`) — including a
    /// declined folder grant, which can end where the last one did without a busy run.
    let outcomeSequence: Int
    /// Why the run failed, in the engine's words, shown after the status once the run is
    /// over (the session's `failureReason`).
    let detail: String?
    /// What the line says in place of `docStatus` while the window waits (`IdleStatusText`);
    /// nil to say the status itself.
    let idleText: String?
    let onCancel: () -> Void
    @State private var announcer = OutcomeAnnouncer()
    @State private var presence = Presence()

    public init(
        docStatus: DocStatus,
        progress: Double,
        isBusy: Bool,
        retryingPassword: Bool = false,
        declinedPrompt: Bool = false,
        outcomeSequence: Int = 0,
        detail: String? = nil,
        idleText: String? = nil,
        onCancel: @escaping () -> Void
    ) {
        self.docStatus = docStatus
        self.progress = progress
        self.isBusy = isBusy
        self.retryingPassword = retryingPassword
        self.declinedPrompt = declinedPrompt
        self.outcomeSequence = outcomeSequence
        self.detail = detail
        self.idleText = idleText
        self.onCancel = onCancel
    }

    public var body: some View {
        HStack(spacing: 10) {
            // The outcome shows as a glyph beside the text, which stays in the primary colour:
            // coloured callout text on the light bar is too faint to read, and a shape does
            // not rest on colour alone. Hidden from VoiceOver, which hears "Succeeded." or
            // "Failed." (or the words "repair is possible") instead.
            if let glyph = StatusGlyph(docStatus) {
                Image(systemName: glyph.systemName)
                    .foregroundStyle(glyph.color)
                    .accessibilityHidden(true)
            }
            Text(statusLine)
                .font(.callout)
                .foregroundStyle(Color.primary)
                .lineLimit(2)
                .help(statusLine)
                .accessibilityLabel("Status")
                .accessibilityValue(spoken(idleText ?? docStatus.spokenLabel))
            Spacer()
            if isBusy {
                ProgressView(value: progress)
                    .frame(width: 120)
                    .accessibilityLabel(label)
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(".", modifiers: .command)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .frame(minHeight: 28)
        .background(.bar)
        // One announcement per outcome — a finished run (verify, repair, extract, create, or
        // a cancel), and the states a window reaches without running (a declined folder
        // grant, a set that cannot be opened) — never during progress.
        .onAppear {
            _ = announcer.observe(docStatus, isBusy: isBusy, sequence: outcomeSequence)
        }
        .onChange(of: isBusy) { observe() }
        .onChange(of: docStatus) { observe() }
        .onChange(of: retryingPassword) { observe() }
        .onChange(of: outcomeSequence) { observe() }
        .onDisappear {
            presence.isShown = false
            // A window that closes itself on its outcome (closing after automatic
            // post-processing) goes while the run is still winding down: say it now.
            if let text = announcer.leaving(
                docStatus, isBusy: isBusy, retryingPassword: retryingPassword,
                declinedPrompt: declinedPrompt)
            {
                AccessibilityNotification.Announcement(spoken(text)).post()
            }
        }
    }

    private func observe() {
        guard
            let text = announcer.observe(
                docStatus, isBusy: isBusy, retryingPassword: retryingPassword,
                declinedPrompt: declinedPrompt, sequence: outcomeSequence)
        else { return }
        // Posted a turn later, and only if the window is still open: closing a busy window
        // cancels its run, and that cancel is not news.
        let presence = presence
        let announcement = spoken(text)
        Task { @MainActor in
            guard presence.isShown else { return }
            AccessibilityNotification.Announcement(announcement).post()
        }
    }

    private var label: String { idleText ?? docStatus.label }

    /// The reason a run failed, once it is over.
    private var shownDetail: String? { isBusy ? nil : detail }

    /// The status, followed by why the run failed when the engine said, or by how far the
    /// run has got while it runs.
    private var statusLine: String {
        DocStatus.line(
            StatusProgressText.make(label, progress: progress, isBusy: isBusy),
            detail: shownDetail)
    }

    private func spoken(_ text: String) -> String { DocStatus.line(text, detail: shownDetail) }
}

/// What the status line says while a window waits, in place of one phrase for three
/// situations: nothing at all in an empty window, that it waits its turn behind another
/// window, or that the set it shows has not been checked yet (a restored window waits to be
/// asked). Nil when the status itself should be said.
enum IdleStatusText {
    static let waitingForTurn = "Waiting for another window to finish…"
    static let notVerified = "Not verified yet. Click Verify to check the files."
    static let notExtracted = "Not extracted yet. Click Extract to extract the archive."

    static func make(
        docStatus: DocStatus, isBusy: Bool, isWaitingForTurn: Bool, hasDocument: Bool,
        isArchive: Bool
    ) -> String? {
        guard !isBusy else { return nil }
        if isWaitingForTurn { return waitingForTurn }
        guard docStatus == .waitingToStart else { return nil }
        guard hasDocument else { return "" }
        return isArchive ? notExtracted : notVerified
    }
}

/// The glyph beside the status line: a green check mark for success, a red octagon for a
/// failure, and a yellow triangle where a repair is possible. None for every other state.
struct StatusGlyph: Equatable {
    let systemName: String
    let color: Color

    init?(_ status: DocStatus) {
        if status.isGreenEndState {
            self.init(systemName: "checkmark.circle.fill", color: .green)
        } else if status.isFailureEndState {
            self.init(systemName: "xmark.octagon.fill", color: .red)
        } else if status == .repairNeeded {
            self.init(systemName: "exclamationmark.triangle.fill", color: .yellow)
        } else {
            return nil
        }
    }

    private init(systemName: String, color: Color) {
        self.systemName = systemName
        self.color = color
    }
}

/// The running status with how far the run has got: "Verifying the files… 42%". The bar
/// beside it shows the same; the figure is what a glance can read.
enum StatusProgressText {
    static func make(_ label: String, progress: Double, isBusy: Bool) -> String {
        guard isBusy, progress > 0, progress.isFinite else { return label }
        let percent = Int((min(progress, 1) * 100).rounded(.down))
        return "\(label) \(percent)%"
    }
}

/// Whether the status bar is still on screen, read by announcements posted a turn later.
@MainActor
private final class Presence {
    var isShown = true
}

/// Decides when the status line is announced to VoiceOver: when the window settles (not busy)
/// on an outcome it was not already showing, or after any run, even one that ends where the
/// last one did. Fed every change of the status and of the busy flag; when both change at once
/// it announces once.
struct OutcomeAnnouncer {
    private var wasBusy = false
    private var lastStatus: DocStatus?
    private var wasRetrying = false
    private var lastSequence = 0

    /// The words to announce for this state, or nil. A wrong-password failure is held back
    /// while the window re-prompts; if the retry is abandoned instead, it is announced then.
    /// `sequence` is the pipeline-end counter: a new end is announced even when it lands on
    /// the status already shown (a second declined folder grant). A declined password prompt
    /// is the user's own cancel and is never announced.
    mutating func observe(
        _ status: DocStatus, isBusy: Bool, retryingPassword: Bool = false,
        declinedPrompt: Bool = false, sequence: Int = 0
    ) -> String? {
        defer {
            wasBusy = isBusy
            lastStatus = status
            wasRetrying = retryingPassword
            lastSequence = sequence
        }
        guard !isBusy, status.isRunOutcome, !retryingPassword, !declinedPrompt else { return nil }
        guard wasBusy || status != lastStatus || wasRetrying || sequence != lastSequence
        else { return nil }
        return status.spokenLabel
    }

    /// The words to announce as the status bar goes away, or nil: an outcome that arrived
    /// while the run was still winding down and was never announced, because the window
    /// closed on it. Not a cancel (closing a busy window cancels it, and a declined password
    /// prompt is the user's own) and not a failure the window was about to retry.
    ///
    /// The arguments are the status bar's values as it goes: the window may close before its
    /// change observers ever saw the last ones.
    func leaving(
        _ status: DocStatus, isBusy: Bool, retryingPassword: Bool = false,
        declinedPrompt: Bool = false
    ) -> String? {
        guard isBusy || wasBusy, status.isRunOutcome, status != .cancelled, !retryingPassword,
            !declinedPrompt
        else { return nil }
        return status.spokenLabel
    }
}

extension DocStatus {
    /// Whether this is how a run ended, worth announcing — not a state the window passes
    /// through (an automatic post-process step that stages an archive without running it
    /// ends busy at `.waitingToStart`).
    var isRunOutcome: Bool {
        switch self {
        case .waitingToStart, .newParFileNeeded, .checking, .repairing, .extracting, .creating:
            return false
        default:
            return true
        }
    }

    /// The status line as VoiceOver says it: the line itself, led by the outcome the screen
    /// shows with a check mark or in the wording, so success and failure are said in words.
    var spokenLabel: String {
        if isGreenEndState { return "Succeeded. " + label }
        if isFailureEndState { return "Failed. " + label }
        return label
    }
}

/// The user-facing status line per document state — shared by the status bar and the
/// unattended-mode failure notifications. (doc-01 §5.1)
extension DocStatus {
    /// A status line followed by the reason a run failed, when there is one.
    static func line(_ text: String, detail: String?) -> String {
        guard let detail, !detail.isEmpty else { return text }
        return text + " " + detail
    }

    var label: String {
        switch self {
        // Said only while a run starts: a window that waits says why (`IdleStatusText`).
        case .waitingToStart: return "Starting…"
        case .folderAccessNeeded: return "Folder access needed — click Grant Folder Access…"
        case .cancelled: return "Canceled."
        case .newParFileNeeded: return "Ready to create."
        case .checking: return "Verifying the files…"
        case .allFilesOK: return "All files are correct."
        case .allFilesOKWithRenames:
            return "All files are correct; misnamed files got their names back."
        case .repairing: return "Repairing files…"
        case .restoredSuccessfully: return "Repair complete."
        case .restoredWithRenames: return "Repair complete; misnamed files got their names back."
        case .repairNeeded: return "Damage found — repair is possible."
        case .needMoreRecovery(let b):
            return
                "Repair not possible: \(b.formatted()) more recovery block\(b == 1 ? "" : "s") needed."
        case .needMoreFiles(let n):
            return
                "Repair not possible: \(n.formatted()) more recovery file\(n == 1 ? "" : "s") needed."
        case .cannotRestore: return "Repair not possible."
        case .onlyNonRecoverableMissing: return "Only files without recovery data are missing."
        case .onlyNonRecoverableMissingWithRenames:
            return
                "Only files without recovery data are missing; misnamed files got their names back."
        case .notValid: return "The PAR file is not valid."
        case .unreliableChecksums:
            return "This set records wrong checksums — make the set again."
        case .internalError: return "Something went wrong. Show the Log for the details."
        case .extracting: return "Extracting files…"
        case .extractedSuccessfully: return "Extraction finished successfully."
        case .extractionFailed: return "Extraction failed."
        case .extractedPartly(let tally): return tally.statusLine
        case .creating: return "Creating recovery data…"
        case .createdSuccessfully: return "Recovery set created successfully."
        case .createFailed: return "Could not create the recovery set."
        case .checksumMismatch(let tally): return tally.statusLine
        case .notChecksumFile: return "This is not a usable checksum file."
        }
    }
}
