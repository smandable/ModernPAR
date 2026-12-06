import Accessibility
import ModernPARCore
import SwiftUI

/// Bottom status line — green on an OK end-state, otherwise primary — plus the progress indicator
/// and Cancel button (Cmd-.). Reproduces the original's status area. (ARCHITECTURE.md §7.2)
public struct StatusBar: View {
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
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
        onCancel: @escaping () -> Void
    ) {
        self.docStatus = docStatus
        self.progress = progress
        self.isBusy = isBusy
        self.retryingPassword = retryingPassword
        self.declinedPrompt = declinedPrompt
        self.outcomeSequence = outcomeSequence
        self.detail = detail
        self.onCancel = onCancel
    }

    public var body: some View {
        HStack(spacing: 10) {
            // Green is the only sign of success besides the wording; with Differentiate
            // Without Color on, a check mark says it too.
            if differentiateWithoutColor, docStatus.isGreenEndState {
                Image(systemName: "checkmark.circle")
                    .foregroundStyle(.green)
                    .accessibilityHidden(true)
            }
            Text(statusLine)
                .font(.callout)
                .foregroundStyle(docStatus.isGreenEndState ? Color.green : Color.primary)
                .lineLimit(2)
                .help(statusLine)
                .accessibilityLabel("Status")
                .accessibilityValue(spoken(docStatus.spokenLabel))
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

    private var label: String { docStatus.label }

    /// The reason a run failed, once it is over.
    private var shownDetail: String? { isBusy ? nil : detail }

    /// The status, followed by why the run failed when the engine said.
    private var statusLine: String { DocStatus.line(label, detail: shownDetail) }

    private func spoken(_ text: String) -> String { DocStatus.line(text, detail: shownDetail) }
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
    /// ends busy at "Waiting to start").
    var isRunOutcome: Bool {
        switch self {
        case .waitingToStart, .newParFileNeeded, .checking, .repairing, .extracting, .creating:
            return false
        default:
            return true
        }
    }

    /// The status line as VoiceOver says it: the line itself, led by the outcome its colour
    /// shows on screen, so success and failure never rest on colour alone.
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
        case .waitingToStart: return "Waiting to start"
        case .folderAccessNeeded: return "Folder access needed — click Grant Folder Access…"
        case .cancelled: return "Canceled."
        case .newParFileNeeded: return "New PAR file should be generated."
        case .checking: return "Verifying the files…"
        case .allFilesOK: return "All files checked out fine."
        case .allFilesOKWithRenames:
            return "All files checked out fine; one or more files were renamed."
        case .repairing: return "Restoring files…"
        case .restoredSuccessfully: return "Files restored successfully."
        case .restoredWithRenames: return "Files restored successfully; one or more were renamed."
        case .repairNeeded: return "Damage found — repair is possible."
        case .needMoreRecovery(let b):
            return "Cannot restore; need \(b) more recovery block\(b == 1 ? "" : "s")."
        case .needMoreFiles(let n):
            return n == 1
                ? "Cannot restore; need one more file." : "Cannot restore; need \(n) more files."
        case .cannotRestore: return "Cannot restore."
        case .onlyNonRecoverableMissing: return "Only non-recoverable files are missing."
        case .onlyNonRecoverableMissingWithRenames:
            return "Only non-recoverable files are missing; one or more files were renamed."
        case .notValid: return "The PAR file is not valid."
        case .unreliableChecksums:
            return "This set records wrong checksums — make the set again."
        case .internalError: return "An internal error occurred during processing."
        case .extracting: return "Extracting files…"
        case .extractedSuccessfully: return "Extraction finished successfully."
        case .extractionFailed: return "Extraction failed."
        case .extractedPartly(let tally):
            return "Partly extracted: \(tally.extracted) of \(tally.total) files; the rest failed."
        case .creating: return "Creating recovery data…"
        case .createdSuccessfully: return "Recovery set created successfully."
        case .createFailed: return "Could not create the recovery set."
        case .checksumMismatch(let tally): return tally.statusLine
        case .notChecksumFile: return "This is not a usable checksum file."
        }
    }
}
