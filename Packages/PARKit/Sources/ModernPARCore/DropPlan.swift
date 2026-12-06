import Foundation

/// What a drop of several items on a set window opens, decided as a whole: each set once
/// (folders scanned for their sets, as a Finder open of folders is), one question when the
/// drop would open more windows than `FolderSetScanner.windowsWithoutAsking`, and a refusal
/// with a reason when it holds more than `FinderServiceRouting.maxItems` items. The window
/// that took the drop opens the first item; every other item opens in a window of its own.
public struct DropPlan: Sendable, Equatable {
    /// One window's worth.
    public enum Item: Sendable, Equatable {
        /// A file or folder that opens as it always has.
        case open(URL)
        /// A set a dropped folder holds, with that folder (its grant covers the set).
        case set(FolderOpenPlan.FoundSet)
    }

    /// In the drop's order; a folder's sets where the folder was.
    public var items: [Item] = []
    /// What stopped a folder scan early, one line per folder that hit a limit.
    public var notes: [String] = []
    /// Sets left out because the drop reached `FolderOpenPlan.maxWindows`.
    public var setsLeftOut = 0

    /// Whether to ask before opening: more windows than open without asking, or a scan
    /// that stopped early.
    public var needsConfirmation: Bool {
        items.count > FolderSetScanner.windowsWithoutAsking || !notes.isEmpty || setsLeftOut > 0
    }

    /// The question's text, for `needsConfirmation`.
    public var question: (title: String, message: String) {
        let count = items.count
        var message =
            "The items you dropped would open \(count.formatted()) \(count == 1 ? "window" : "windows"): this one shows the first, and each of the others opens in its own window."
        if setsLeftOut > 0 {
            message +=
                " Only the first \(FolderOpenPlan.maxWindows.formatted()) sets open; \(setsLeftOut.formatted()) more were found."
        }
        for note in notes { message += " " + note }
        return ("Open \(count.formatted()) \(count == 1 ? "Item" : "Items")?", message)
    }

    /// Why a drop opens nothing.
    public enum Refusal: Error, Equatable, Sendable {
        case tooManyItems(Int)

        public var message: String {
            switch self {
            case .tooManyItems(let count):
                return
                    "ModernPAR opens at most \(FinderServiceRouting.maxItems.formatted()) dropped items at a time, and \(count.formatted()) were dropped. Drop fewer items, or drop the folder that holds them."
            }
        }
    }

    /// Plans a drop of `urls`, scanning each dropped folder with `scan` (blocking; call off
    /// the main actor). A drop holding nothing to verify or extract plans its first item, so
    /// the window says why it cannot open it.
    public static func make(
        _ urls: [URL], isDirectory: (URL) -> Bool,
        scan: (URL) -> FolderSetScanner.Result
    ) -> Result<DropPlan, Refusal> {
        let targets: [URL]
        switch FinderServiceRouting.verifyTargets(from: urls, isDirectory: isDirectory) {
        case .success(let found): targets = found
        case .failure(.tooManyItems(let count)): return .failure(.tooManyItems(count))
        case .failure: targets = Array(urls.prefix(1))
        }
        let folders = FolderOpenPlan.make(targets, isDirectory: isDirectory, scan: scan)
        let setsByFolder = Dictionary(grouping: folders.sets, by: { $0.folder })
        let plainOpens = Set(folders.plainOpens)
        var plan = DropPlan(notes: folders.notes, setsLeftOut: folders.setsLeftOut)
        for target in targets {
            if let sets = setsByFolder[target] {
                plan.items.append(contentsOf: sets.map(Item.set))
            } else if plainOpens.contains(target) {
                plan.items.append(.open(target))
            }
        }
        return .success(plan)
    }

    /// `make` with the real scanner.
    public static func make(_ urls: [URL], includingSubfolders: Bool) -> Result<DropPlan, Refusal> {
        make(urls, isDirectory: FinderServiceRouting.isDirectory) {
            FolderSetScanner.scan($0, includingSubfolders: includingSubfolders)
        }
    }
}
