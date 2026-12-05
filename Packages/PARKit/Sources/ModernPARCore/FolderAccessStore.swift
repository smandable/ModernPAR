import Foundation

/// Persists the one-time "grant this folder" powerbox results as app-scoped security-scoped
/// bookmarks, so re-opening a set never re-prompts. Opening a single `.par2` grants only that
/// file; verify/repair needs the whole folder. (ARCHITECTURE.md §5.2; ROADMAP Phase 3)
public enum FolderAccessStore {
    private static let defaultsKey = "FolderAccessBookmarks"

    /// Remembers a folder the user granted via the open panel (the panel URL itself carries
    /// the grant; the bookmark makes it durable across launches).
    public static func remember(_ folderURL: URL) {
        guard let bookmark = try? ScopedAccess.bookmark(for: folderURL) else { return }
        var stored = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Data] ?? [:]
        stored[folderURL.standardizedFileURL.path] = bookmark
        UserDefaults.standard.set(stored, forKey: defaultsKey)
    }

    /// A stored bookmark for `folderURL` (or an ancestor — a grant on a parent covers children).
    public static func bookmark(forFolder folderURL: URL) -> Data? {
        let stored = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Data] ?? [:]
        var path = folderURL.standardizedFileURL.path
        while true {
            if let bookmark = stored[path] { return bookmark }
            let parent = (path as NSString).deletingLastPathComponent
            if parent == path || parent.isEmpty { return nil }
            path = parent
        }
    }

    /// Test/maintenance hook.
    public static func removeAll() {
        UserDefaults.standard.removeObject(forKey: defaultsKey)
    }
}

/// Bridges Finder open-with / dock-drop URLs — and the Finder services' selections — from
/// AppKit (App target delegate, `FinderServicesProvider`) to the SwiftUI layer (package):
/// events can arrive before any view exists at cold launch, so URLs buffer until a window
/// installs the handler. (ROADMAP Phase 3; GitHub issue #1)
@MainActor
public enum OpenFilesBroker {
    private static var handler: (([URL]) -> Void)?
    private static var pendingURLs: [URL] = []

    public static func installHandler(_ newHandler: @escaping ([URL]) -> Void) {
        handler = newHandler
        if !pendingURLs.isEmpty {
            let urls = pendingURLs
            pendingURLs = []
            newHandler(urls)
        }
    }

    /// Fed from two places: the set window's `onOpenURL` (SwiftUI hands it the first URL of
    /// an open event) and the app delegate's `application(_:open:)`, which then receives only
    /// the remaining URLs — often none. An empty delivery is a no-op.
    public static func deliver(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        if let handler {
            handler(urls)
        } else {
            pendingURLs.append(contentsOf: urls)
        }
    }

    /// Whether a window has installed the handlers yet. False only between launch and the
    /// first window appearing — and for good when the app was launched by a Finder service,
    /// which (unlike an open-with launch) creates no window by itself.
    public static var hasHandler: Bool { handler != nil }

    // MARK: Create requests (Finder service "Create PAR2 Set with ModernPAR")

    private static var createHandler: (([URL]) -> Void)?
    private static var pendingCreates: [[URL]] = []

    /// Same buffering contract as `installHandler`, for files to stage in a new PAR2 create
    /// window. Each delivery is one selection and becomes one window.
    public static func installCreateHandler(_ newHandler: @escaping ([URL]) -> Void) {
        createHandler = newHandler
        let pending = pendingCreates
        pendingCreates = []
        for urls in pending { newHandler(urls) }
    }

    public static func deliverCreate(_ urls: [URL]) {
        if let createHandler {
            createHandler(urls)
        } else {
            pendingCreates.append(urls)
        }
    }
}

/// Tracks in-flight operations app-wide so quit can be blocked while work is running
/// (`applicationShouldTerminate` → ask). Sessions are held WEAKLY: a window closed mid-parse
/// deallocates its session, and a strong identifier set would block quit for the rest of the
/// launch on an operation that no longer exists. (ROADMAP Phase 3)
@MainActor
public final class OperationRegistry {
    public static let shared = OperationRegistry()
    private let busySessions = NSHashTable<AnyObject>.weakObjects()

    public var busyCount: Int { busySessions.allObjects.count }

    public func setBusy(_ busy: Bool, session: AnyObject) {
        if busy {
            busySessions.add(session)
        } else {
            busySessions.remove(session)
        }
    }
}

/// Counts engine runs that are still UNWINDING after their session stopped tracking them: a
/// cancelled run keeps owning its files (and any staging folder) until the blocking engine
/// call returns, so quit must also wait for this to reach zero — otherwise close-then-quit
/// kills the process mid-write and leaves litter behind. Engines enter on their worker queue
/// before the blocking call and leave after every cleanup `defer` has run. (Phase 4 review)
public final class EngineDrainRegistry: @unchecked Sendable {
    public static let shared = EngineDrainRegistry()
    private let lock = NSLock()
    private var count = 0

    public func enter() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    public func leave() {
        lock.lock()
        count -= 1
        lock.unlock()
    }

    public var activeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}
