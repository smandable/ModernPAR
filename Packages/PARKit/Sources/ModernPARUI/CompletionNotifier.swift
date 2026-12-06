import ModernPARCore
import SwiftUI

/// Posts a window's "operation finished" notification: one per verify, repair or create
/// pipeline, decided by `CompletionNotices` and delivered by `ExtractionNotifier`. The set
/// window feeds it every run end and its post-processing decision; the create window
/// feeds it run ends only.
@MainActor
final class CompletionNotifier {
    private var notices = CompletionNotices()
    /// Delivers a notice. Tests replace it to see what would be posted.
    static var post: (CompletionNotice) -> Void = { ExtractionNotifier.shared.notify($0) }

    /// From `onChange(of: session.runEnded)`.
    func runEnded(_ session: OperationSession, settings: ModernPARCore.Settings) {
        let notice = notices.runEnded(
            session.lastRunEnd, context: Self.context(session, settings: settings))
        if let notice { Self.post(notice) }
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
        if let notice { Self.post(notice) }
    }

    private static func context(
        _ session: OperationSession, settings: ModernPARCore.Settings
    ) -> CompletionNoticeContext {
        // The set's .par2 for a verify, the new .par2 for a create, the archive for a chained
        // extraction. Show in Finder reveals the created set, or the verified one — unless it
        // is already gone (a repair with "Move PAR files to the Trash" on trashes the set,
        // anchor included, before the run end is recorded): then it opens the set's folder.
        let document = session.anchorURL ?? session.openedURL
        let target = session.placedURL ?? session.anchorURL
        let folder = target?.deletingLastPathComponent()
        // Looked up inside the folder's remembered grant: a new set written under a grant
        // from an earlier launch is out of reach outside it, and Show in Finder would open
        // the folder instead of selecting the set.
        let choose = {
            RevealAction.choose(
                file: target, folder: folder,
                exists: { FileManager.default.fileExists(atPath: $0.path) })
        }
        let action = folder.map { FolderAccessStore.withAccess(toFolder: $0, choose) } ?? choose()
        let file: URL? =
            switch action {
            case .selectFile(let url): url
            case .openFolder, .nothing: nil
            }
        return CompletionNoticeContext(
            documentName: document?.lastPathComponent ?? "the set",
            revealURL: file, revealFolder: folder,
            unattended: settings.unattendedOperation)
    }
}
