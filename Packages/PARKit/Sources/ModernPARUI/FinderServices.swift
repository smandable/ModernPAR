import AppKit
import ModernPARCore
import SwiftUI

/// The Finder services declared under `NSServices` in the app's Info.plist — shown in
/// Finder's right-click menu (Quick Actions / Services) for matching selections. The app
/// delegate installs one instance as `NSApp.servicesProvider`; AppKit calls these methods on
/// the main thread, launching the app first when it is not running. Both hand off to
/// `OpenFilesBroker`, so a service behaves exactly like opening the same items from Finder:
/// same windows, auto-verify/repair, post-processing, multi-open queue and folder-grant
/// flow. (GitHub issue #1)
@MainActor
public final class FinderServicesProvider: NSObject {
    /// "Verify or Extract with ModernPAR" — `NSMessage` = `verifyWithModernPAR`.
    @objc(verifyWithModernPAR:userData:error:)
    public func verifyWithModernPAR(
        _ pasteboard: NSPasteboard, userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        switch FinderServiceRouting.verifyTargets(from: Self.fileURLs(on: pasteboard)) {
        case .success(let targets):
            AppActivation.activate()
            OpenFilesBroker.deliver(targets)
            Self.ensureAWindowWillClaim()
        case .failure(let rejection):
            error.pointee = rejection.message as NSString
        }
    }

    /// "Create PAR2 Set with ModernPAR" — `NSMessage` = `createPAR2SetWithModernPAR`.
    @objc(createPAR2SetWithModernPAR:userData:error:)
    public func createPAR2SetWithModernPAR(
        _ pasteboard: NSPasteboard, userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        switch FinderServiceRouting.createSources(from: Self.fileURLs(on: pasteboard)) {
        case .success(let sources):
            AppActivation.activate()
            OpenFilesBroker.deliverCreate(sources)
            Self.ensureAWindowWillClaim()
        case .failure(let rejection):
            error.pointee = rejection.message as NSString
        }
    }

    /// A Finder service that LAUNCHES the app gets no window: AppKit sends no open event, so
    /// SwiftUI never creates the default window whose claimant would pick up the buffered
    /// request. If no live window has registered shortly after delivery, ask SwiftUI
    /// for a new untitled window — the step AppKit takes for a Dock click with no windows. (A
    /// reopen event is not enough: an unrelated visible window, such as Sparkle's first-run
    /// alert, makes it a no-op.) The pristine window then claims the request exactly as it
    /// does for a Finder open-with launch.
    static func ensureAWindowWillClaim() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            guard !OpenFilesBroker.hasLiveClaimant, let delegate = NSApp.delegate,
                delegate.applicationShouldOpenUntitledFile?(NSApp) != false
            else { return }
            _ = delegate.applicationOpenUntitledFile?(NSApp)
        }
    }

    /// The selection's file URLs, read as URL objects (Finder writes one file URL per
    /// selected item; reading them through the pasteboard is what hands the sandboxed app
    /// access to those items, the same per-item grant a drop carries — sibling files still
    /// need the folder grant, which the opened window asks for). The legacy filenames type
    /// is only a fallback for senders that write nothing else.
    static func fileURLs(on pasteboard: NSPasteboard) -> [URL] {
        let urls =
            pasteboard.readObjects(
                forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
            ?? []
        let legacyPaths =
            urls.isEmpty
            ? pasteboard.propertyList(
                forType: NSPasteboard.PasteboardType("NSFilenamesPboardType")) as? [String] ?? []
            : []
        return FinderServiceRouting.fileURLs(urls, legacyPaths: legacyPaths)
    }
}

/// Stages Finder-service files in a PAR2 create window: on appear for a window opened by
/// `AppModel.makeCreateRoute(staging:)`, and later for an untouched create window that
/// claimed a service request (`OpenFilesClaimant`). A window that already has files, has run,
/// or authors PAR1 passes the request on to a new create window instead. Files go through
/// `CreateModel.addInBackground` — the drop path — so a selected folder is added with its
/// subfolders and a selection with no common folder degrades exactly as dropping it would.
struct CreateSourcesInbox: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    let routeID: UUID?
    let create: CreateModel
    let session: OperationSession

    func body(content: Content) -> some View {
        content
            .onAppear {
                if let routeID { model.createWindowAppeared(routeID) }
                ingest()
            }
            .onDisappear {
                if let routeID { model.createWindowDisappeared(routeID) }
            }
            .onChange(of: pending) { _, _ in ingest() }
    }

    private var pending: [URL]? { routeID.flatMap { model.pendingCreateSources[$0] } }

    private func ingest() {
        guard let routeID else { return }
        let sources = model.takeCreateSources(for: routeID)
        guard !sources.isEmpty else { return }
        if create.kind == .par2, create.items.isEmpty, !create.isCollecting, !session.isBusy,
            session.log.isEmpty
        {
            Task { await create.addInBackground(sources) }
        } else {
            openWindow(value: model.makeCreateRoute(staging: sources))
        }
    }
}
