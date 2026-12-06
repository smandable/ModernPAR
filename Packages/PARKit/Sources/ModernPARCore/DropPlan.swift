import Foundation

/// What a drop of several items on a set window holds, decided as a whole: each set once
/// (folders scanned for their sets, as a Finder open of folders is), or a refusal with a
/// reason when it holds more than `FinderServiceRouting.maxItems` items. `DropOpening` then
/// decides what of it opens where.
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

extension DropPlan.Item {
    /// The file a window opening this item claims in `OpeningSets`: the item itself, or the
    /// set's own file.
    public var claimURL: URL {
        switch self {
        case .open(let url): return url
        case .set(let found): return found.anchor
        }
    }
}

/// What a planned drop opens, once every item is checked against the sets other windows hold
/// (`OpeningSets`) and given a route: the first item that opens goes into the window that
/// took the drop when that window is free, the others into windows of their own. Items whose
/// set another window holds open nothing; that window comes forward instead. The question,
/// when one is needed, counts what will actually open.
@MainActor
public struct DropOpening {
    /// An item that opens in a window of its own, with that window's route.
    public struct Opening {
        public let item: DropPlan.Item
        public let route: SessionRoute

        public init(item: DropPlan.Item, route: SessionRoute) {
            self.item = item
            self.route = route
        }
    }

    /// The item the window that took the drop opens itself, if any.
    public var here: DropPlan.Item?
    public var elsewhere: [Opening] = []
    /// Windows holding sets the drop left out, to bring forward.
    public var heldBy: [UUID] = []
    /// How many items were left out because another window holds their set.
    public var heldCount = 0
    public var notes: [String] = []
    public var setsLeftOut = 0

    /// Windows the drop opens or fills, this one included.
    public var windowCount: Int { elsewhere.count + (here == nil ? 0 : 1) }

    /// Whether to ask first: more windows than open without asking, or a folder scan that
    /// stopped early.
    public var needsConfirmation: Bool {
        windowCount > 0
            && (windowCount > FolderSetScanner.windowsWithoutAsking || !notes.isEmpty
                || setsLeftOut > 0)
    }

    /// The question's title and text, for `needsConfirmation`.
    public var question: (title: String, message: String) {
        let count = windowCount
        var message: String
        if here != nil {
            message =
                "The items you dropped would open in \(count.formatted()) windows: this one shows the first, and each of the others opens in a new window."
        } else {
            message =
                "The items you dropped would open \(count.formatted()) new \(count == 1 ? "window" : "windows"), one for each."
        }
        if heldCount > 0 {
            message +=
                " \(heldCount.formatted()) more \(heldCount == 1 ? "is" : "are") already open in another window, which comes forward instead."
        }
        if setsLeftOut > 0 {
            message +=
                " Only the first \(FolderOpenPlan.maxWindows.formatted()) sets open; \(setsLeftOut.formatted()) more were found."
        }
        for note in notes { message += " " + note }
        return ("Open \(count.formatted()) \(count == 1 ? "Window" : "Windows")?", message)
    }

    /// Decides the drop. `windowIsFree`: the window that took it can open an item itself;
    /// `makeRoute` gives an item's window its route, or nil when it cannot be opened.
    public static func make(
        _ plan: DropPlan, openingSets: OpeningSets, windowIsFree: Bool,
        isDirectory: (URL) -> Bool = FinderServiceRouting.isDirectory,
        makeRoute: (DropPlan.Item) -> SessionRoute?
    ) -> DropOpening {
        var opening = DropOpening(notes: plan.notes, setsLeftOut: plan.setsLeftOut)
        var byPath: [String: DropPlan.Item] = [:]
        for item in plan.items { byPath[item.claimURL.standardizedFileURL.path] = item }
        let sorted = openingSets.sort(plan.items.map(\.claimURL), isDirectory: isDirectory)
        opening.heldBy = sorted.heldBy
        opening.heldCount = plan.items.count - sorted.admitted.count
        for url in sorted.admitted {
            guard let item = byPath[url.standardizedFileURL.path] else { continue }
            if opening.here == nil, opening.elsewhere.isEmpty, windowIsFree {
                opening.here = item
            } else if let route = makeRoute(item) {
                opening.elsewhere.append(Opening(item: item, route: route))
            }
        }
        return opening
    }
}
