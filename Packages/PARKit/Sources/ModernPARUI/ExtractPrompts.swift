import AppKit
import ModernPARCore
import UserNotifications

/// Modal password prompt for protected archives — the original's modal dialog, AppKit-style
/// like the other powerbox panels. (ROADMAP Phase 4 "password prompt-once-and-reuse": the
/// engine caches the first answer for the whole archive; this prompt fires once per run.)
@MainActor
enum PasswordPrompt {
    /// `archiveName` is the archive's file name, extension included.
    static func present(archiveName: String, previousAttemptFailed: Bool) -> String? {
        let alert = make(archiveName: archiveName, previousAttemptFailed: previousAttemptFailed)
        guard alert.alert.runModal() == .alertFirstButtonReturn else { return nil }
        let password = alert.field.stringValue
        return password.isEmpty ? nil : password
    }

    /// The prompt, built apart from running it so its wording and its Extract button can be
    /// checked.
    static func make(archiveName: String, previousAttemptFailed: Bool) -> Prompt {
        let alert = NSAlert()
        alert.messageText =
            previousAttemptFailed
            ? "Wrong Password for “\(archiveName)”" : "Password Required"
        alert.informativeText =
            previousAttemptFailed
            ? "The password did not match. Enter the password to try again."
            : "“\(archiveName)” is password-protected. Enter the password to extract it."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.setAccessibilityLabel("Password")
        field.placeholderString = "Password"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        let extract = alert.addButton(withTitle: "Extract")
        alert.addButton(withTitle: "Cancel")
        // Extract stays off until something is typed: an empty password only ends the run
        // with "this archive is password-protected".
        let gate = ExtractGate(field: field, button: extract)
        gate.update()
        return Prompt(alert: alert, field: field, extract: extract, gate: gate)
    }

    struct Prompt {
        let alert: NSAlert
        let field: NSSecureTextField
        let extract: NSButton
        /// Kept alive with the prompt: it enables Extract as the field changes.
        let gate: ExtractGate
    }

    /// Enables the Extract button while the password field holds something.
    final class ExtractGate: NSObject, NSTextFieldDelegate {
        private let field: NSSecureTextField
        private let button: NSButton

        init(field: NSSecureTextField, button: NSButton) {
            self.field = field
            self.button = button
            super.init()
            field.delegate = self
        }

        func update() {
            button.isEnabled = !field.stringValue.isEmpty
        }

        func controlTextDidChange(_ notification: Notification) {
            update()
        }
    }
}

/// Bridges the engine's async password request to the modal prompt on the main actor.
/// The engine thread waits cooperatively (cancellable) while the prompt is up.
/// Unattended operation never prompts — it declines, the original's "empty password" safe
/// default (the run fails with password-needed instead of blocking on a dialog).
public final class UIPasswordProvider: PasswordProvider {
    private let previousAttemptFailed: Bool
    private let unattended: Bool

    public init(previousAttemptFailed: Bool = false, unattended: Bool = false) {
        self.previousAttemptFailed = previousAttemptFailed
        self.unattended = unattended
    }

    public func password(forVolume name: String) async -> String? {
        guard !unattended else { return nil }
        let failed = previousAttemptFailed
        return await MainActor.run {
            PasswordPrompt.present(archiveName: name, previousAttemptFailed: failed)
        }
    }
}

/// The destination-conflict dialog: ask / overwrite / keep-both / cancel. The persisted
/// default answer (`existingUnrarDestinationAction`, doc-01 §5.4) auto-answers without a
/// dialog; unattended operation forces the keep-both safe default. (ROADMAP Phase 7)
public struct UIConflictResolver: ConflictResolver {
    private let defaultPolicy: ConflictPolicy
    private let unattended: Bool

    public init(defaultPolicy: ConflictPolicy = .ask, unattended: Bool = false) {
        self.defaultPolicy = defaultPolicy
        self.unattended = unattended
    }

    public func resolve(conflictAt url: URL) async -> ConflictPolicy {
        if unattended { return .keepBoth }
        if defaultPolicy != .ask { return defaultPolicy }
        return await MainActor.run {
            let alert = NSAlert()
            alert.messageText = "“\(url.lastPathComponent)” already exists"
            alert.informativeText =
                "The destination folder already contains an item with this name. Overwrite moves the existing item to the Trash."
            alert.addButton(withTitle: "Keep Both")
            alert.addButton(withTitle: "Overwrite")
            alert.addButton(withTitle: "Overwrite All")
            alert.addButton(withTitle: "Cancel")
            switch alert.runModal() {
            case .alertFirstButtonReturn: return .keepBoth
            case .alertSecondButtonReturn: return .overwrite
            case .alertThirdButtonReturn: return .overwriteAll
            default: return .cancel
            }
        }
    }
}

/// Posts the "extraction finished" notification with Show in Finder. (ROADMAP Phase 4
/// demoable milestone: "a notification fires with Show in Finder".)
@MainActor
public final class ExtractionNotifier: NSObject, UNUserNotificationCenterDelegate {
    public static let shared = ExtractionNotifier()
    private var prepared = false

    /// Marks a run-finished notice (`notify(_:)`) for presentation and Show in Finder.
    private nonisolated static let runFinishedKey = "runFinished"

    /// One permission request in flight, shared by every notification posted while it is
    /// unanswered (several windows finishing under the first-run prompt).
    private lazy var authorization = SharedAuthorization<UNMutableNotificationContent>(
        request: { completion in
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) {
                granted, _ in
                Task { @MainActor in completion(granted) }
            }
        },
        deliver: { content in
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(
                    identifier: UUID().uuidString, content: content, trigger: nil))
        })

    /// Must run before app launch finishes (AppDelegate): the system delivers notification
    /// clicks only to a delegate installed by then, and the action category must already be
    /// registered when a click on an old (pre-relaunch) notification arrives.
    public func prepare() {
        // UNUserNotificationCenter traps outside a real app bundle (previews, swift test).
        guard Bundle.main.bundleIdentifier != nil, !prepared else { return }
        prepared = true
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let show = UNNotificationAction(identifier: "show-in-finder", title: "Show in Finder")
        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: "extraction-finished", actions: [show], intentIdentifiers: []),
            UNNotificationCategory(
                identifier: "operation-finished", actions: [show], intentIdentifiers: []),
        ])
    }

    public func notifyExtractionFinished(of url: URL) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        prepare()
        let content = UNMutableNotificationContent()
        content.title = "Extraction finished"
        content.body = "“\(url.lastPathComponent)” was extracted."
        content.userInfo = ["path": url.path]
        content.categoryIdentifier = "extraction-finished"
        content.sound = .default
        post(content)
    }

    /// A verify, repair or create finished (`CompletionNotices` decides when and what).
    /// Same permission flow as "Extraction finished", but quiet while ModernPAR is the
    /// active app (`NoticePresentation`), and Show in Finder selects the file if it still
    /// exists, else opens the set's folder (`RevealAction`).
    public func notify(_ notice: CompletionNotice) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        prepare()
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        var info: [String: Any] = [Self.runFinishedKey: true]
        if let file = notice.revealURL { info["path"] = file.path }
        if let folder = notice.revealFolder { info["folder"] = folder.path }
        content.userInfo = info
        if notice.canReveal { content.categoryIdentifier = "operation-finished" }
        content.sound = .default
        post(content)
    }

    /// Unattended operation surfaces errors as notifications instead of dialogs
    /// (doc-01 §5.1 `UnattendedOperation`).
    public func notifyFailure(documentName: String, status: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        prepare()
        let content = UNMutableNotificationContent()
        content.title = "ModernPAR could not process “\(documentName)”"
        content.body = status
        content.sound = .default
        post(content)
    }

    private func post(_ content: UNMutableNotificationContent) {
        // Added from the authorization answer: adding while authorization is still
        // undetermined silently drops the very first notification. Never waits.
        authorization.submit(content)
    }

    // Called only while ModernPAR is frontmost. "Extraction finished" and unattended
    // failures banner even then (a background extraction window may be hidden); a
    // run-finished notice goes quietly to Notification Center while the app is active.
    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let isRunFinished =
            notification.request.content.userInfo[Self.runFinishedKey] as? Bool ?? false
        let appIsActive = await MainActor.run { NSApp.isActive }
        switch NoticePresentation.choose(isRunFinished: isRunFinished, appIsActive: appIsActive)
        {
        case .listOnly: return [.list]
        case .bannerAndSound: return [.banner, .sound]
        }
    }

    // Both the default click and the explicit action reveal the output.
    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let info = response.notification.request.content.userInfo
        let path = info["path"] as? String
        if info[Self.runFinishedKey] as? Bool ?? false {
            let folder = info["folder"] as? String
            await MainActor.run { Self.revealRunFinished(path: path, folder: folder) }
            return
        }
        guard let path else { return }
        let url = URL(fileURLWithPath: path)
        await MainActor.run {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    /// Show in Finder for a run-finished notice, possibly long after it was posted: the
    /// file if it is still there, else the set's folder; never anything outside it.
    private static func revealRunFinished(path: String?, folder: String?) {
        let file = path.map { URL(fileURLWithPath: $0) }
        let folderURL = folder.map { URL(fileURLWithPath: $0, isDirectory: true) }
        // The click may come after a relaunch: re-open the remembered folder grant so the
        // existence checks see the set's folder.
        var scoped: URL?
        if let folderURL, let data = FolderAccessStore.bookmark(forFolder: folderURL),
            let scope = try? ScopedAccess.resolve(data), scope.didStart
        {
            scoped = scope.url
        }
        defer { scoped?.stopAccessingSecurityScopedResource() }
        switch RevealAction.choose(
            file: file, folder: folderURL,
            exists: { FileManager.default.fileExists(atPath: $0.path) })
        {
        case .selectFile(let url): NSWorkspace.shared.activateFileViewerSelecting([url])
        case .openFolder(let url): NSWorkspace.shared.open(url)
        case .nothing: NSSound.beep()
        }
    }
}
