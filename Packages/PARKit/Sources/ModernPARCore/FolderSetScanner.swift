import Foundation

/// Finds every PAR2 and PAR1 set in an opened folder and, optionally, its subfolders (v1.3).
/// Each set appears once however many of its volumes are present, chosen by the same grouping
/// the Finder service applies to a selection (`FinderServiceRouting.parSetRepresentatives`).
///
/// Bounded so a huge tree or a slow network volume cannot run away with it: a depth limit, a
/// cap on folders and directory entries looked at and on sets found, symbolic links never
/// followed (so no loops), packages and hidden folders skipped. It checks for task
/// cancellation between folders; a single folder listing on a dead volume is the longest it
/// can block. Breadth-first, so the sets nearest the opened folder come first.
public enum FolderSetScanner {
    public struct Limits: Sendable, Equatable {
        /// Subfolder levels below the opened folder.
        public var maxDepth: Int
        /// Folders listed, the opened one included.
        public var maxFolders: Int
        /// Directory entries looked at, over every folder.
        public var maxEntries: Int
        /// Sets found before the scan stops.
        public var maxSets: Int

        public init(
            maxDepth: Int = 8, maxFolders: Int = 5_000, maxEntries: Int = 200_000,
            maxSets: Int = 500
        ) {
            self.maxDepth = maxDepth
            self.maxFolders = maxFolders
            self.maxEntries = maxEntries
            self.maxSets = maxSets
        }
    }

    public struct Result: Sendable, Equatable {
        /// One file per set — the one to open — nearest first.
        public var anchors: [URL] = []
        /// Set when a limit stopped the scan early: what to tell the user.
        public var limitNote: String?
        /// The scan was cancelled; `anchors` holds what was found until then.
        public var wasCancelled = false
    }

    /// More sets than this in one folder-open asks before opening a window for each.
    public static let windowsWithoutAsking = 10

    public static func scan(
        _ folder: URL, includingSubfolders: Bool, limits: Limits = Limits()
    ) -> Result {
        var result = Result()
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey]
        var level: [URL] = [folder]
        var depth = 0
        var folders = 0
        var entries = 0
        let shown = folder.lastPathComponent
        while !level.isEmpty {
            var nextLevel: [URL] = []
            for directory in level {
                if Task.isCancelled {
                    result.wasCancelled = true
                    return result
                }
                folders += 1
                if folders > limits.maxFolders {
                    result.limitNote =
                        "Stopped looking for sets after \(limits.maxFolders.formatted()) folders in “\(shown)”. Open a subfolder to find sets further in."
                    return result
                }
                guard
                    let contents = try? FileManager.default.contentsOfDirectory(
                        at: directory, includingPropertiesForKeys: keys,
                        options: [.skipsHiddenFiles])
                else { continue }
                entries += contents.count
                var files: [URL] = []
                var subfolders: [URL] = []
                for url in contents {
                    let values = try? url.resourceValues(forKeys: Set(keys))
                    if values?.isSymbolicLink == true { continue }
                    if values?.isDirectory == true {
                        if values?.isPackage != true { subfolders.append(url) }
                    } else {
                        files.append(url)
                    }
                }
                for anchor in FinderServiceRouting.parSetRepresentatives(files) {
                    result.anchors.append(anchor)
                    if result.anchors.count >= limits.maxSets {
                        result.limitNote =
                            "Stopped looking after finding \(limits.maxSets.formatted()) sets in “\(shown)”."
                        return result
                    }
                }
                if entries > limits.maxEntries {
                    result.limitNote =
                        "Stopped looking for sets after \(limits.maxEntries.formatted()) items in “\(shown)”. Open a subfolder to find sets further in."
                    return result
                }
                if includingSubfolders, depth < limits.maxDepth {
                    nextLevel.append(
                        contentsOf: subfolders.sorted {
                            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent)
                                == .orderedAscending
                        })
                } else if includingSubfolders, !subfolders.isEmpty, result.limitNote == nil {
                    result.limitNote =
                        "Did not look more than \(limits.maxDepth) folders deep inside “\(shown)”."
                }
            }
            level = nextLevel
            depth += 1
        }
        return result
    }
}
