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

    /// Runs `body` inside the remembered grant covering `folderURL`, when there is one. A
    /// grant remembered in an earlier launch reaches the folder only while its scope is
    /// open, so even a check that a file exists must run inside it.
    public static func withAccess<T>(toFolder folderURL: URL, _ body: () -> T) -> T {
        guard let bookmark = bookmark(forFolder: folderURL),
            let scope = try? ScopedAccess.resolve(bookmark)
        else { return body() }
        defer { if scope.didStart { scope.url.stopAccessingSecurityScopedResource() } }
        return body()
    }

    /// Test/maintenance hook.
    public static func removeAll() {
        UserDefaults.standard.removeObject(forKey: defaultsKey)
    }
}

/// Routes opened files from AppKit and SwiftUI entry points — the set window's `onOpenURL`,
/// the app delegate's `application(_:open:)`, and the Finder services — to a live window.
///
/// Each set window registers a `Claimant` while it is on screen and unregisters when it goes
/// away; deliveries go to the most recently registered LIVE claimant. With none (cold launch
/// before the first window appears, or every window closed) requests buffer until one
/// registers. Handler ownership follows window lifetime: a closed window can never claim an
/// open, run a set headless, or call a dead `openWindow`. (ROADMAP Phase 3; GitHub issue #1)
@MainActor
public final class OpenFilesRouter {
    /// One window's handlers.
    public struct Claimant {
        /// Files to open (verify/repair or extract), from Finder open-with, a dock drop, or the
        /// "Verify or Extract" service.
        public let open: ([URL]) -> Void
        /// Files to stage in a PAR2 create window ("Create PAR2 Set" service). One delivery
        /// is one selection.
        public let create: ([URL]) -> Void
        /// Opens a planned folder open (`FolderOpenSequencer`) through this window: its
        /// plain items, its sets (asking first when the plan says to), and — on the last
        /// turn of a burst that opened sets — closes the window if it is still pristine.
        /// Returns whether the plan's sets were opened.
        public let openPlan: (FolderOpenPlan, FolderOpenSequencer.Turn) -> Bool

        public init(
            open: @escaping ([URL]) -> Void, create: @escaping ([URL]) -> Void,
            openPlan: @escaping (FolderOpenPlan, FolderOpenSequencer.Turn) -> Bool = { _, _ in
                false
            }
        ) {
            self.open = open
            self.create = create
            self.openPlan = openPlan
        }
    }

    /// Identifies one registration; only its owner can remove it.
    public struct Token: Hashable, Sendable {
        let id = UUID()
    }

    private var live: [(token: Token, claimant: Claimant, number: Int)] = []
    /// Registrations so far; each live one carries its number, so a test can tell the window
    /// it made from one an earlier test left.
    private(set) var registrations = 0
    private var pendingOpens: [URL] = []
    private var pendingCreates: [[URL]] = []
    private var claimantWaiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    /// Whether any window is registered to receive requests right now.
    public var hasLiveClaimant: Bool { !live.isEmpty }

    /// The number of the registration that receives requests now, if any.
    var currentRegistration: Int? { live.last?.number }

    /// Registers a window (it becomes the current receiver) and hands it anything buffered.
    public func register(_ claimant: Claimant) -> Token {
        let token = Token()
        registrations += 1
        live.append((token, claimant, registrations))
        let waiters = claimantWaiters
        claimantWaiters = []
        for waiter in waiters { waiter.resume() }
        if !pendingOpens.isEmpty {
            let urls = pendingOpens
            pendingOpens = []
            claimant.open(urls)
        }
        let creates = pendingCreates
        pendingCreates = []
        for urls in creates { claimant.create(urls) }
        return token
    }

    /// The window that receives requests now — read when the work is applied, not when it
    /// was asked for, so a window that closed in between is never used. With none live,
    /// waits for the next window to register.
    public func currentClaimant() async -> Claimant {
        while true {
            if let current = live.last?.claimant { return current }
            await withCheckedContinuation { claimantWaiters.append($0) }
        }
    }

    /// Removes exactly this registration (a no-op if it is already gone); the previously
    /// registered live window, if any, becomes the receiver again.
    public func unregister(_ token: Token) {
        live.removeAll { $0.token == token }
    }

    /// Fed from the set window's `onOpenURL` (SwiftUI hands it the first URL of an open
    /// event), the app delegate's `application(_:open:)` (the remaining URLs — often none),
    /// and the "Verify or Extract" service. Only file URLs pass; an empty delivery is a no-op.
    public func deliver(_ urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty else { return }
        if let current = live.last?.claimant {
            current.open(files)
        } else {
            pendingOpens.append(contentsOf: files)
        }
    }

    /// A "Create PAR2 Set" selection; same routing and buffering as `deliver`.
    public func deliverCreate(_ urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty else { return }
        if let current = live.last?.claimant {
            current.create(files)
        } else {
            pendingCreates.append(files)
        }
    }
}

/// The sets windows are opening or still working on, so that opening several files of one
/// set (its index and volumes, several parts of a RAR) opens one window, not one per file.
/// Finder's open does
/// not arrive in one piece — the first file reaches a window's `onOpenURL`, the rest the app
/// delegate — so a set is remembered from the moment a window takes it until that window's
/// work ends (the moment its multi-open ticket settles) or it closes. Opening the set again
/// after that opens it again.
@MainActor
public final class OpeningSets {
    private var keyByOwner: [UUID: String] = [:]
    /// How to bring each on-screen window forward, by owner.
    private var bringForwardByOwner: [UUID: @MainActor () -> Void] = [:]

    public init() {}

    /// The items of one open to act on: each set once (collapsed as the Finder service does),
    /// leaving out sets a window is already opening or working on.
    public func admit(
        _ urls: [URL], isDirectory: (URL) -> Bool = FinderServiceRouting.isDirectory
    ) -> [URL] {
        sort(urls, isDirectory: isDirectory).admitted
    }

    /// `admit`, plus the windows holding the sets it left out, in the order they came up.
    public func sort(
        _ urls: [URL], isDirectory: (URL) -> Bool = FinderServiceRouting.isDirectory
    ) -> (admitted: [URL], heldBy: [UUID]) {
        var admitted: [URL] = []
        var heldBy: [UUID] = []
        for url in FinderServiceRouting.collapsingSets(urls, isDirectory: isDirectory) {
            let key = FinderServiceRouting.openKey(for: url, isDirectory: isDirectory)
            let holders = keyByOwner.filter { $0.value == key }.map(\.key)
                .sorted { $0.uuidString < $1.uuidString }
            if holders.isEmpty {
                admitted.append(url)
            } else {
                heldBy.append(contentsOf: holders.filter { !heldBy.contains($0) })
            }
        }
        return (admitted, heldBy)
    }

    /// The window `owner` is on screen and can be brought forward with `bringForward`.
    public func register(owner: UUID, bringForward: @escaping @MainActor () -> Void) {
        bringForwardByOwner[owner] = bringForward
    }

    /// The window `owner` left the screen.
    public func unregister(owner: UUID) {
        bringForwardByOwner.removeValue(forKey: owner)
    }

    /// An open left out a set that a window holds: that window comes forward, so the open
    /// visibly went somewhere. The first holder on screen is used; none on screen does nothing.
    public func bringForward(_ owners: [UUID]) {
        for owner in owners {
            if let bringForward = bringForwardByOwner[owner] {
                bringForward()
                return
            }
        }
    }

    /// The window `owner` (its route id) is opening `url`.
    public func claim(
        _ url: URL, owner: UUID, isDirectory: (URL) -> Bool = FinderServiceRouting.isDirectory
    ) {
        keyByOwner[owner] = FinderServiceRouting.openKey(for: url, isDirectory: isDirectory)
    }

    /// The window's work on what it opened has ended, or it closed (a no-op without a claim).
    public func release(owner: UUID) {
        keyByOwner.removeValue(forKey: owner)
    }
}

/// The app's single `OpenFilesRouter`.
@MainActor
public enum OpenFilesBroker {
    public static let shared = OpenFilesRouter()

    public static func register(_ claimant: OpenFilesRouter.Claimant) -> OpenFilesRouter.Token {
        shared.register(claimant)
    }

    public static func unregister(_ token: OpenFilesRouter.Token) { shared.unregister(token) }
    public static func deliver(_ urls: [URL]) { shared.deliver(urls) }
    public static func deliverCreate(_ urls: [URL]) { shared.deliverCreate(urls) }

    /// False before the first window appears and whenever every window is closed — including
    /// for good after a Finder service launched the app, which creates no window by itself.
    public static var hasLiveClaimant: Bool { shared.hasLiveClaimant }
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
