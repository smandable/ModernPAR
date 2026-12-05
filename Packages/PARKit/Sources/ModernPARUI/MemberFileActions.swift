import AppKit
import ModernPARCore
import Observation
import Quartz

/// Read access to a set's folder through its remembered sandbox grant, held for as long as
/// Finder or Quick Look needs the files. Without a remembered grant nothing starts, and the
/// files are reachable only if the sandbox already allows them (the app's container, or a
/// folder the open panel just handed over); callers check readability and fail quietly.
@MainActor
final class SetFolderAccess {
    private var scopedURL: URL?

    init(folder: URL) {
        if let bookmark = FolderAccessStore.bookmark(forFolder: folder),
            let resolved = try? ScopedAccess.resolve(bookmark)
        {
            if resolved.didStart { scopedURL = resolved.url }
        }
    }

    /// Ends access. Safe to call more than once.
    func end() {
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = nil
    }
}

/// The verify list's per-file actions: Show in Finder, Quick Look and Copy Name.
@MainActor
enum MemberFileActions {
    /// Whether any of `entries` can be shown or previewed: a set folder is known (not an
    /// archive's entry list) and at least one file is on disk under its own name.
    static func canOpen(_ entries: [FileEntry], setFolder: URL?) -> Bool {
        setFolder != nil && entries.contains { !$0.status.isMissingFromDisk }
    }

    /// The most files one action hands to Finder or Quick Look. Select All on a 32 768-file
    /// set would otherwise check every file on disk on the main thread and give Finder a
    /// selection it takes ages to draw.
    static let maxItems = 100
    /// The most rows one action checks on disk, so a selection of files that are mostly gone
    /// cannot scan the whole set either.
    static let maxRowsChecked = 1_000

    /// What one action found on disk.
    struct Found {
        /// The files to hand over, in order: at most `maxItems`.
        var urls: [URL]
        /// The rows that could be on disk (every row not marked missing).
        var candidates: Int
        /// How many of those were checked on disk: at most `maxRowsChecked`.
        var checked: Int
    }

    /// The on-disk URLs of `entries` that exist (and, for Quick Look, can be read), in order,
    /// up to `maxItems` of them from the first `maxRowsChecked` rows that are not missing.
    /// Call inside a `SetFolderAccess` so a granted folder is reachable.
    static func lookUp(_ entries: [FileEntry], in folder: URL, readable: Bool) -> Found {
        let fileManager = FileManager.default
        var found = Found(urls: [], candidates: 0, checked: 0)
        for entry in entries where !entry.status.isMissingFromDisk {
            found.candidates += 1
            guard found.urls.count < maxItems, found.checked < maxRowsChecked else { continue }
            found.checked += 1
            guard
                let url = SetMemberLocation.url(ofMember: entry.nameOnDisk, inSetFolder: folder)
            else { continue }
            let present =
                readable
                ? fileManager.isReadableFile(atPath: url.path)
                : fileManager.fileExists(atPath: url.path)
            if present { found.urls.append(url) }
        }
        return found
    }

    static func urls(of entries: [FileEntry], in folder: URL, readable: Bool) -> [URL] {
        lookUp(entries, in: folder, readable: readable).urls
    }

    /// The output-log line for an action that did not take every selected file, or nil when
    /// it took them all. `action` is the menu command ("Show in Finder", "Quick Look").
    static func limitNote(_ found: Found, action: String) -> String? {
        if found.urls.count == maxItems, found.candidates > maxItems {
            return
                "\(action) took the first \(maxItems) of \(found.candidates.formatted()) selected files."
        }
        if found.checked == maxRowsChecked, found.candidates > maxRowsChecked {
            let result =
                found.urls.isEmpty
                ? "found none of them on disk" : "found \(found.urls.count.formatted()) on disk"
            return
                "\(action) checked the first \(maxRowsChecked.formatted()) of \(found.candidates.formatted()) selected files and \(result)."
        }
        return nil
    }

    /// A menu command's title for a selection of `count` files: it names the limit when the
    /// selection is larger than one action takes.
    static func title(_ action: String, selected count: Int) -> String {
        guard count > maxItems else { return action }
        switch action {
        case "Show in Finder": return "Show First \(maxItems) in Finder"
        default: return "\(action) First \(maxItems)"
        }
    }

    /// Selects the files in a Finder window. Beeps when none of them is there. `log` gets a
    /// line when the selection was larger than one action takes.
    static func reveal(
        _ entries: [FileEntry], setFolder: URL?, log: ((String) -> Void)? = nil
    ) {
        guard let setFolder else {
            NSSound.beep()
            return
        }
        let access = SetFolderAccess(folder: setFolder)
        defer { access.end() }
        let found = lookUp(entries, in: setFolder, readable: false)
        if let note = limitNote(found, action: "Show in Finder") { log?(note) }
        guard !found.urls.isEmpty else {
            NSSound.beep()
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting(found.urls)
    }

    /// Puts the names on the pasteboard, one item per file — the same as Edit ▸ Copy.
    static func copyNames(_ entries: [FileEntry]) {
        guard !entries.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects(entries.map { $0.name as NSString })
    }
}

/// The Quick Look panel is one per app while every window's list drives its own preview, so
/// this records which list is showing it. The File menu reads it to close the panel when the
/// panel itself is key (the set window's focused actions are gone then), and a closing window
/// takes its preview down with it.
@MainActor
@Observable
final class QuickLookOwner {
    static let shared = QuickLookOwner()

    /// The list showing the panel, if any.
    private(set) var owner: UUID?

    var isShowing: Bool { owner != nil }

    func claim(_ list: UUID) { owner = list }

    func release(_ list: UUID) {
        if owner == list { owner = nil }
    }

    /// Closes the panel. Its list hears about it through its preview binding.
    func close() {
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible {
            QLPreviewPanel.shared().close()
        }
        owner = nil
    }

    /// Closes the panel if `list` is showing it — for a list that is going away.
    func close(ifOwnedBy list: UUID) {
        if owner == list { close() }
    }
}
