import Foundation

/// What one open action does with the folders in it (v1.3): a Finder open-with of several
/// items, a Dock drop, a Finder service call (up to `FinderServiceRouting.maxItems` items).
/// Every folder is scanned first, the sets found are counted across the WHOLE action and
/// each set appears once — a folder and its own subfolder, or a selected volume and the
/// folder holding it, do not open one set twice — so the window count is known, and asked
/// about, once for the action rather than once per folder.
public struct FolderOpenPlan: Sendable, Equatable {
    /// One window to open: a set, with the folder whose grant covers it.
    public struct FoundSet: Sendable, Equatable {
        public let folder: URL
        public let anchor: URL
    }

    /// The sets the action's folders hold, each once, in the order the folders came.
    public var sets: [FoundSet] = []
    /// Items that open as they always have, in order: files that are not a set found here,
    /// and folders holding no PAR set (a checksum file in one still opens, as before).
    public var plainOpens: [URL] = []
    /// What stopped a scan early, one line per folder that hit a limit.
    public var notes: [String] = []
    /// Sets left out because the action reached `maxWindows`.
    public var setsLeftOut = 0

    /// The most windows one action opens.
    public static let maxWindows = 500

    /// Whether to ask before opening: more windows than `FolderSetScanner.windowsWithoutAsking`,
    /// or a scan that stopped early (the user should know some sets were not looked for).
    public var needsConfirmation: Bool {
        sets.count > FolderSetScanner.windowsWithoutAsking || !notes.isEmpty || setsLeftOut > 0
    }

    /// Plans `urls`, scanning each folder with `scan` (blocking; call off the main actor).
    public static func make(
        _ urls: [URL], isDirectory: (URL) -> Bool,
        scan: (URL) -> FolderSetScanner.Result
    ) -> FolderOpenPlan {
        var plan = FolderOpenPlan()
        var seenAnchors: Set<String> = []
        var seenSets: Set<String> = []
        let kinds = urls.map(isDirectory)
        var emptyFolders: Set<Int> = []
        for (index, folder) in urls.enumerated() where kinds[index] {
            if Task.isCancelled { break }
            let result = scan(folder)
            if let note = result.limitNote { plan.notes.append(note) }
            if result.anchors.isEmpty {
                emptyFolders.insert(index)
                continue
            }
            for anchor in result.anchors {
                let path = anchor.resolvingSymlinksInPath().standardizedFileURL.path
                guard seenAnchors.insert(path).inserted else { continue }
                if let key = FinderServiceRouting.parSetKey(for: anchor) { seenSets.insert(key) }
                if plan.sets.count < maxWindows {
                    plan.sets.append(FoundSet(folder: folder, anchor: anchor))
                } else {
                    plan.setsLeftOut += 1
                }
            }
        }
        // Files after the folders are known: a selected volume of a set a folder already
        // brings is left out. Everything else keeps the action's order.
        for (index, url) in urls.enumerated() {
            if kinds[index] {
                if emptyFolders.contains(index) { plan.plainOpens.append(url) }
            } else if let key = FinderServiceRouting.parSetKey(for: url), seenSets.contains(key) {
                continue
            } else {
                plan.plainOpens.append(url)
            }
        }
        return plan
    }

    /// `make` with the real scanner.
    public static func make(_ urls: [URL], includingSubfolders: Bool) -> FolderOpenPlan {
        make(urls, isDirectory: FinderServiceRouting.isDirectory) {
            FolderSetScanner.scan($0, includingSubfolders: includingSubfolders)
        }
    }

    /// The question's text, for `needsConfirmation`.
    public var question: (title: String, message: String) {
        let count = sets.count
        var message =
            "The items you opened hold \(count.formatted()) PAR \(count == 1 ? "set" : "sets"). Each opens in its own window."
        if setsLeftOut > 0 {
            message +=
                " Only the first \(Self.maxWindows.formatted()) open; \(setsLeftOut.formatted()) more were found."
        }
        for note in notes { message += " " + note }
        return ("Open \(count.formatted()) PAR \(count == 1 ? "Set" : "Sets")?", message)
    }
}
