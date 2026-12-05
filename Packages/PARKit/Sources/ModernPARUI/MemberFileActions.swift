import AppKit
import ModernPARCore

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

    /// The on-disk URLs of `entries` that exist (and, for Quick Look, can be read). Call
    /// inside a `SetFolderAccess` so a granted folder is reachable.
    static func urls(
        of entries: [FileEntry], in folder: URL, readable: Bool
    ) -> [URL] {
        let fileManager = FileManager.default
        return entries.lazy
            .filter { !$0.status.isMissingFromDisk }
            .compactMap { SetMemberLocation.url(ofMember: $0.nameOnDisk, inSetFolder: folder) }
            .filter {
                readable
                    ? fileManager.isReadableFile(atPath: $0.path)
                    : fileManager.fileExists(atPath: $0.path)
            }
    }

    /// Selects the files in a Finder window. Beeps when none of them is there.
    static func reveal(_ entries: [FileEntry], setFolder: URL?) {
        guard let setFolder else {
            NSSound.beep()
            return
        }
        let access = SetFolderAccess(folder: setFolder)
        defer { access.end() }
        let found = urls(of: entries, in: setFolder, readable: false)
        guard !found.isEmpty else {
            NSSound.beep()
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting(found)
    }

    /// Puts the names on the pasteboard, one item per file — the same as Edit ▸ Copy.
    static func copyNames(_ entries: [FileEntry]) {
        guard !entries.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects(entries.map { $0.name as NSString })
    }
}
