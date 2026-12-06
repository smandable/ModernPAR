import AppKit
import ModernPARCore
import SwiftUI

/// File ▸ Open Recent's items and Clear Menu. A view of its own, so the menu follows the
/// list as it changes.
struct RecentItemsMenuContent: View {
    let recents: RecentsStore
    let open: (RecentItem) -> Void

    var body: some View {
        ForEach(recents.items) { item in
            Button(recents.menuTitle(for: item)) { open(item) }
        }
        if !recents.items.isEmpty {
            Divider()
        }
        Button("Clear Menu") { recents.clear() }
            .disabled(recents.items.isEmpty)
    }
}

/// What choosing an Open Recent item leads to. The saved bookmark is the item's grant; its
/// folder's grant is not, so an item whose folder grant has gone opens as any open does and
/// the window asks for the folder through the usual flow. An item that can no longer be
/// found says so and leaves the list.
@MainActor
enum RecentOpening {
    enum Outcome: Equatable {
        /// Open `url`, using `bookmark` for access.
        case open(URL, bookmark: Data)
        /// The item is gone (moved to the Trash, deleted, or on a disk that is not there).
        case gone(name: String)
    }

    static func resolve(_ item: RecentItem, in recents: RecentsStore) -> Outcome {
        guard let resolved = try? ScopedAccess.resolve(item.bookmark) else {
            recents.remove(item.id)
            return .gone(name: item.displayName)
        }
        defer {
            if resolved.didStart { resolved.url.stopAccessingSecurityScopedResource() }
        }
        let url = resolved.url
        let inTrash = url.standardizedFileURL.pathComponents.contains(".Trash")
        guard !inTrash, FileManager.default.fileExists(atPath: url.path) else {
            recents.remove(item.id)
            return .gone(name: item.displayName)
        }
        var bookmark = item.bookmark
        if resolved.isStale, let fresh = try? ScopedAccess.bookmark(for: url) {
            recents.refresh(item.id, bookmark: fresh, at: url)
            bookmark = fresh
        }
        return .open(url, bookmark: bookmark)
    }

    /// The alert for an item that can no longer be found.
    static func reportGone(name: String) {
        let alert = NSAlert()
        alert.messageText = goneTitle(name)
        alert.informativeText = goneMessage
        AppActivation.activate()
        alert.runModal()
    }

    static func goneTitle(_ name: String) -> String { "“\(name)” can no longer be found." }
    static let goneMessage =
        "It may have been moved to the Trash, deleted, or be on a disk that is not connected. It has been removed from Open Recent."
}
