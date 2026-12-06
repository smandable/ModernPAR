import Foundation
import Observation

/// A recently opened item: a PAR set, checksum file, archive or folder. We hand-roll "Open
/// Recent" because the WindowGroup scene model does not inherit `NSDocumentController`.
/// (ARCHITECTURE.md §7.1)
public struct RecentItem: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    /// The item's name when it was opened: what the menu shows.
    public var displayName: String
    /// Where the item was when it was opened; one entry per place.
    public var path: String
    /// A security-scoped bookmark for the item, so it can be opened again after a relaunch
    /// without a panel (the app-scope bookmark entitlement the windows' routes already use).
    public var bookmark: Data

    public init(id: UUID = UUID(), displayName: String, path: String, bookmark: Data) {
        self.id = id
        self.displayName = displayName
        self.path = path
        self.bookmark = bookmark
    }
}

/// File ▸ Open Recent's list, newest first. Kept in the preferences when the app gives it a
/// defaults domain; without one (tests, previews) it lives in memory only.
@MainActor
@Observable
public final class RecentsStore {
    /// The preferences key the list is kept under.
    public static let defaultsKey = "RecentItems"
    /// As many items as Finder-style Open Recent menus show.
    public static let limit = 10

    public private(set) var items: [RecentItem] = []
    @ObservationIgnored private let defaults: UserDefaults?

    public init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        if let data = defaults?.data(forKey: Self.defaultsKey),
            let saved = try? JSONDecoder().decode([RecentItem].self, from: data)
        {
            items = Array(saved.prefix(Self.limit))
        }
    }

    /// Puts `item` at the top, replacing an earlier entry for the same place.
    public func add(_ item: RecentItem) {
        items.removeAll { $0.path == item.path }
        items.insert(item, at: 0)
        if items.count > Self.limit { items.removeLast(items.count - Self.limit) }
        save()
    }

    /// Records an item the user opened. Nothing is recorded when no bookmark can be made for
    /// it (the app no longer has access to it).
    public func record(_ url: URL) {
        guard let bookmark = try? ScopedAccess.bookmark(for: url) else { return }
        let path = url.standardizedFileURL.path
        add(RecentItem(displayName: url.lastPathComponent, path: path, bookmark: bookmark))
    }

    /// Takes an item off the list: it can no longer be found.
    public func remove(_ id: RecentItem.ID) {
        items.removeAll { $0.id == id }
        save()
    }

    /// File ▸ Open Recent ▸ Clear Menu.
    public func clear() {
        items = []
        save()
    }

    /// Keeps a fresh bookmark for an item whose saved one resolved as stale (the item was
    /// moved or renamed), along with where it is now.
    public func refresh(_ id: RecentItem.ID, bookmark: Data, at url: URL) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].bookmark = bookmark
        items[index].path = url.standardizedFileURL.path
        items[index].displayName = url.lastPathComponent
        save()
    }

    /// The menu title for `item`: its name, followed by its folder's name when another item
    /// on the list has the same name ("data.par2 — Show A").
    public func menuTitle(for item: RecentItem) -> String {
        let sameName = items.filter { $0.displayName == item.displayName }
        guard sameName.count > 1 else { return item.displayName }
        let folder = URL(fileURLWithPath: item.path).deletingLastPathComponent().lastPathComponent
        return "\(item.displayName) — \(folder)"
    }

    private func save() {
        guard let defaults else { return }
        if items.isEmpty {
            defaults.removeObject(forKey: Self.defaultsKey)
        } else if let data = try? JSONEncoder().encode(items) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }
}
