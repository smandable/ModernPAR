import ModernPARCore
import SwiftUI

/// Posts a window's "operation finished" notification: one per verify, repair or create
/// pipeline, decided by `CompletionNotices` and delivered by `ExtractionNotifier`. The set
/// window feeds it every run end and its post-processing decision; the create window
/// feeds it run ends only.
@MainActor
final class CompletionNotifier {
    private var notices = CompletionNotices()

    /// From `onChange(of: session.runEnded)`.
    func runEnded(_ session: OperationSession, settings: ModernPARCore.Settings) {
        let notice = notices.runEnded(
            session.lastRunEnd, context: Self.context(session, settings: settings))
        if let notice { ExtractionNotifier.shared.notify(notice) }
    }

    /// From `onChange(of: session.postProcessReady)`, once the automatic post-process has
    /// run (or was skipped because it is off).
    func postProcessResolved(
        _ session: OperationSession, chainedIntoExtraction: Bool,
        settings: ModernPARCore.Settings
    ) {
        let notice = notices.postProcessResolved(
            session.lastRunEnd, chainedIntoExtraction: chainedIntoExtraction,
            context: Self.context(session, settings: settings))
        if let notice { ExtractionNotifier.shared.notify(notice) }
    }

    private static func context(
        _ session: OperationSession, settings: ModernPARCore.Settings
    ) -> CompletionNoticeContext {
        // The set's .par2 for a verify, the new .par2 for a create, the archive for a chained
        // extraction. Show in Finder reveals the created set, or the verified one.
        let document = session.anchorURL ?? session.openedURL
        return CompletionNoticeContext(
            documentName: document?.lastPathComponent ?? "the set",
            revealURL: session.placedURL ?? session.anchorURL,
            unattended: settings.unattendedOperation)
    }
}
