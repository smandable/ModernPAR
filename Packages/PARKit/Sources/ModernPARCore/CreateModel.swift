import Foundation
import Observation

/// The build-a-set window's state: the source file list, the create options, and the derived
/// preview (computed block size, source/recovery block counts). Pure model — the window binds
/// to it; the engine run goes through `OperationSession.startCreate`. (ROADMAP Phase 6)
///
/// A PAR2 set may span subfolders (v1.3): every file lives under one common ROOT folder, the
/// set records each file by its path relative to that root with `/` separators (as the PAR2
/// spec and par2cmdline's base path do), and the recovery files are written in the root.
/// A dropped folder is the root of what it holds, so its own files sit at the top of the set;
/// files from several places widen the root to their deepest common folder. A PAR1 set has no
/// paths, so a PAR1 window keeps the original one-folder rule.
///
/// Folder walking rules (`collect`): hidden files and folders are left out (Finder does not
/// show them, and `.DS_Store` changes whenever Finder looks at a folder); packages and bundles
/// are folders like any other, so their files are protected; symbolic links are never followed
/// or stored (so a walk can neither leave the folder nor loop) and are counted in a note;
/// folders that cannot be read are named in a note; a tree holding more files than one PAR2
/// set can protect is refused whole rather than cut short at an arbitrary file.
@MainActor
@Observable
public final class CreateModel {
    /// One source file row.
    public struct Item: Identifiable, Equatable, Sendable {
        /// The file's path with its folders' symbolic links resolved (`realpath`), so every
        /// item shares the root's spelling byte for byte — the engine strips the root from
        /// each path by length.
        public let id: URL
        /// The file's path inside the set's root, `/`-separated: what the set records and the
        /// list shows. Updated when the root changes.
        public internal(set) var relativePath: String
        /// The folder this file was added from (a dropped folder, or a file's own folder),
        /// resolved. The root is the deepest folder containing every item's anchor.
        public let anchor: String
        public var name: String { relativePath }
        public var url: URL { id }
        /// 0 when the size could not be read.
        public var sizeBytes: UInt64
        /// The size was READ as 0. An unreadable file is not "empty": it stays in the set and
        /// the engine reports it.
        public var isEmpty: Bool
        public init(
            url: URL, sizeBytes: UInt64, isEmpty: Bool = false, relativePath: String? = nil,
            anchor: String? = nil
        ) {
            self.id = url
            self.sizeBytes = sizeBytes
            self.isEmpty = isEmpty
            self.relativePath = relativePath ?? url.lastPathComponent
            self.anchor = anchor ?? url.deletingLastPathComponent().path
        }
    }

    public private(set) var items: [Item] = []
    public var options = CreateOptions()
    /// What the most recent add attempt left out or noticed (cleared by the next add).
    public private(set) var notes: [String] = []
    /// The most recent add attempt's notes as one message (nil when it had none).
    public var lastRejection: String? { notes.isEmpty ? nil : notes.joined(separator: " ") }

    /// Which format this window authors. PAR2 uses `options`; PAR1 uses the volume knobs
    /// below (the original's SaveOptions panel; ROADMAP Phase 8).
    public let kind: ParKind
    /// How the PAR1 volume count is derived (doc-01 §5.2; seeded from the Par1 Settings tab).
    public var par1VolumeMode: Settings.Par1VolumeMode = .byFileCount
    /// "Number of files per Pnn" when deriving by file count, as typed: a value outside 1…99
    /// is a validation error, and the volume count is worked out from the nearest valid one.
    public var par1FilesPerVolume = 10
    /// The fixed Pnn count, independent of the number of files. 0…99, or a validation error.
    public var par1FixedVolumeCount = 9

    /// The values "Files per Pnn volume" may take (`WrongNumFilesPerPARErr`).
    public nonisolated static let par1FilesPerVolumeRange = 1...99
    /// The values a fixed Pnn count may take (`WrongNumPARErr`).
    public nonisolated static let par1FixedVolumeCountRange = 0...99

    public nonisolated static func clampedFilesPerVolume(_ value: Int) -> Int {
        min(max(value, par1FilesPerVolumeRange.lowerBound), par1FilesPerVolumeRange.upperBound)
    }

    public nonisolated static func clampedFixedVolumeCount(_ value: Int) -> Int {
        min(
            max(value, par1FixedVolumeCountRange.lowerBound), par1FixedVolumeCountRange.upperBound)
    }

    public init(kind: ParKind = .par2) {
        self.kind = kind
    }

    /// The PAR1 volume count the current knobs produce.
    public var par1VolumeCount: Int {
        switch par1VolumeMode {
        case .fixed:
            return par1FixedVolumeCount
        case .byFileCount:
            guard !items.isEmpty else { return 0 }
            // Whatever was typed (`Int.max`, 0, a negative), the count comes from a value in
            // 1…99, rounded up without adding the divisor first, so it can neither trap nor
            // overflow; `validationErrors` reports the typed value.
            let perVolume = Self.clampedFilesPerVolume(par1FilesPerVolume)
            return (items.count - 1) / perVolume + 1
        }
    }

    /// The set's root folder: where the recovery files are written and what every recorded
    /// path is relative to (nil when empty). For PAR1 it is the one folder holding every file.
    public private(set) var root: URL?

    /// The root, under its older name.
    public var folder: URL? { root }

    /// A default output `.par2` name: the root folder's name, or the first file's stem.
    public var defaultParName: String {
        guard let root else { return "recovery" }
        let folderName = root.lastPathComponent
        if !folderName.isEmpty, folderName != "/" { return folderName }
        return (items.first?.url.lastPathComponent as NSString?)?.deletingPathExtension
            ?? "recovery"
    }

    /// Adds files and folders (a drop, the Add panel, the Finder service). Folders are walked
    /// here, on the caller's thread; a window should call `collect` off the main actor and
    /// hand the result to `apply` instead. Returns the relative paths actually added.
    @discardableResult
    public func add(_ urls: [URL]) -> [String] {
        apply(Self.collect(urls, kind: kind))
    }

    /// True while `addInBackground` is walking folders.
    public private(set) var isCollecting = false
    private var collectingCount = 0

    /// `add` with the folder walk off the main actor, so a large tree or a slow network
    /// volume never stalls the window. Walks run side by side, but adds land in the order they
    /// were asked for: each waits for the one before it to be applied, so which of two
    /// conflicting drops wins (two folders for a PAR1 set, say) never depends on which walk
    /// happened to finish first.
    @discardableResult
    public func addInBackground(_ urls: [URL]) async -> [String] {
        collectingCount += 1
        isCollecting = true
        defer {
            collectingCount -= 1
            isCollecting = collectingCount > 0
        }
        let kind = self.kind
        let walking = Task.detached(priority: .userInitiated) {
            Self.collect(urls, kind: kind)
        }
        let previous = lastAdd
        let applying = Task { @MainActor [weak self] () -> [String] in
            await previous?.value
            let collected = await walking.value
            return self?.apply(collected) ?? []
        }
        lastAdd = Task { _ = await applying.value }
        return await applying.value
    }

    /// The most recent `addInBackground`'s apply, which the next one waits for.
    @ObservationIgnored private var lastAdd: Task<Void, Never>?

    // MARK: - Collecting (file I/O, any thread)

    /// What one dropped item contributed.
    public struct Group: Sendable {
        /// The item as it was dropped, for notes.
        public var source: URL
        /// The resolved folder the item counts from: the folder itself, or a file's folder.
        public var anchor: String
        /// Resolved file URLs and their sizes (nil = could not be read).
        public var files: [(url: URL, size: UInt64?)]
        /// Notes to show whatever happens to the group.
        public var notes: [String] = []
        /// Set when the whole group is refused.
        public var refusal: String?
    }

    /// The result of walking a drop, ready for `apply`.
    public struct Collected: Sendable {
        public var groups: [Group]
    }

    /// The deepest folder level a walk descends to.
    public nonisolated static let maxDepth = 64
    /// The most directory entries one walk looks at before giving up on the tree.
    public nonisolated static let maxEntriesVisited = 250_000

    /// Expands `urls` into the files they hold: a file stays itself (even a symbolic link the
    /// user picked, as before); a folder is walked recursively for PAR2 and one level for PAR1
    /// (`CreateModel`'s folder rules). Pure file I/O, safe off the main actor; checks for task
    /// cancellation between folders.
    public nonisolated static func collect(
        _ urls: [URL], kind: ParKind, maxEntries: Int = maxEntriesVisited
    ) -> Collected {
        var groups: [Group] = []
        for url in urls {
            if Task.isCancelled { break }
            var info = stat()
            if stat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR {
                let resolved = SetMemberPaths.realPath(url.path) ?? url.standardizedFileURL.path
                groups.append(walk(url, resolved: resolved, kind: kind, maxEntries: maxEntries))
            } else {
                let file = resolvedFileURL(url)
                groups.append(
                    Group(
                        source: url, anchor: file.deletingLastPathComponent().path,
                        files: [(file, CreateRequest.sourceFileSize(of: file))]))
            }
        }
        return Collected(groups: groups)
    }

    /// A picked file's path as the disk spells it: its folders' links resolved, and its own
    /// name too unless the file IS a link (a link the user picked stays a link, as before).
    /// Every path is used in the spelling `URL.path` returns, which decomposes accented
    /// names: the engine records whatever bytes it is handed, and the root must be a byte-wise
    /// prefix of every file path.
    nonisolated static func resolvedFileURL(_ url: URL) -> URL {
        var info = stat()
        if lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) != S_IFLNK,
            let real = SetMemberPaths.realPath(url.path)
        {
            return URL(fileURLWithPath: real)
        }
        let parent = url.deletingLastPathComponent()
        let resolvedParent =
            SetMemberPaths.realPath(parent.path) ?? parent.standardizedFileURL.path
        return URL(fileURLWithPath: resolvedParent + "/" + url.lastPathComponent)
    }

    private nonisolated static func walk(
        _ source: URL, resolved: String, kind: ParKind, maxEntries: Int
    ) -> Group {
        let shownName = CreateRequest.displayName(of: source)
        // Anchors and file paths are compared in the spelling `URL.path` gives (it decomposes
        // accented names), which is the spelling every path handed to the engine has.
        var group = Group(
            source: source, anchor: URL(fileURLWithPath: resolved, isDirectory: true).path,
            files: [])
        var pending: [(path: String, relative: String, depth: Int)] = [(resolved, "", 0)]
        var visited = 0
        var links = 0
        var unreadable: [String] = []
        var tooDeep = false
        var skippedSubfolders = false
        while let next = pending.popLast() {
            if Task.isCancelled { break }
            // Path-based listing keeps each name exactly as stored on disk.
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: next.path)
            else {
                unreadable.append(next.relative.isEmpty ? shownName : next.relative)
                continue
            }
            var subfolders: [(path: String, relative: String)] = []
            for name in names {
                visited += 1
                guard !name.hasPrefix(".") else { continue }
                let path = next.path + "/" + name
                var info = stat()
                guard lstat(path, &info) == 0, info.st_flags & UInt32(UF_HIDDEN) == 0 else {
                    continue
                }
                let relative = next.relative.isEmpty ? name : next.relative + "/" + name
                switch info.st_mode & S_IFMT {
                case S_IFLNK:
                    links += 1
                case S_IFREG:
                    group.files.append((URL(fileURLWithPath: path), UInt64(info.st_size)))
                case S_IFDIR:
                    if kind == .par1 {
                        skippedSubfolders = true
                    } else if next.depth + 1 > maxDepth {
                        tooDeep = true
                    } else {
                        subfolders.append((path, relative))
                    }
                default:
                    break  // devices, sockets, pipes: nothing to protect
                }
            }
            if group.files.count > CreateOptions.maxSourceBlocks {
                group.files = []
                group.refusal =
                    "“\(shownName)” holds more than \(CreateOptions.maxSourceBlocks.formatted()) files — more than one PAR2 set can protect — so nothing from it was added. Add a smaller folder."
                return group
            }
            if visited > maxEntries {
                // Fewer files than the ceiling so far, but too many items to look through.
                group.files = []
                group.refusal =
                    "“\(shownName)” holds more than \(maxEntries.formatted()) items, more than ModernPAR looks through for one set, so nothing from it was added. Add a smaller folder."
                return group
            }
            for folder in subfolders.sorted(by: { $0.relative > $1.relative }) {
                pending.append((folder.path, folder.relative, next.depth + 1))
            }
        }
        if skippedSubfolders {
            group.notes.append(
                "Only the files directly inside “\(shownName)” were added — a PAR1 set has no folders, so its subfolders were skipped. A PAR2 set can protect them."
            )
        }
        if links > 0 {
            group.notes.append(
                links == 1
                    ? "1 symbolic link in “\(shownName)” was skipped — a set protects files, not links."
                    : "\(links) symbolic links in “\(shownName)” were skipped — a set protects files, not links."
            )
        }
        if !unreadable.isEmpty {
            let first = CreateRequest.displayName(unreadable[0])
            group.notes.append(
                unreadable.count == 1
                    ? "ModernPAR could not read the folder “\(first)”, so its files were not added."
                    : "ModernPAR could not read \(unreadable.count) folders (the first is “\(first)”), so their files were not added."
            )
        }
        if tooDeep {
            group.notes.append(
                "Folders nested more than \(maxDepth) levels deep inside “\(shownName)” were skipped."
            )
        }
        if group.files.isEmpty, unreadable.isEmpty, group.refusal == nil {
            group.notes.append("“\(shownName)” holds no files to protect.")
        }
        return group
    }

    // MARK: - Applying (main actor)

    /// Adds what `collect` found, enforcing the root rule: PAR2 files must share one folder
    /// (at least two levels below `/`, on the same disk), PAR1 files must all be in ONE
    /// folder. A group that breaks the rule is skipped whole, with a note. Returns the
    /// relative paths added.
    @discardableResult
    public func apply(_ collected: Collected) -> [String] {
        // Linear in the files added: every set below is built once per call, the root is
        // re-checked only when a group brings a folder not seen yet, and the observed
        // `items` and `notes` are written once at the end (a write per group copied them).
        var newNotes: [String] = []
        var known = Set(items.map(\.url.path))
        var anchors = Set(items.map(\.anchor))
        anchorsHashed += anchors.count
        // The earlier anchors' common folder, by path alone: they passed the check when they
        // were added, and a check now could fail on a disk that went away since — which must
        // not leave the next folder checked against nothing but itself.
        var currentRoot = Self.commonFolder(of: anchors)
        var newItems: [Item] = []
        var addedPaths: Set<String> = []
        for group in collected.groups {
            newNotes.append(contentsOf: group.notes)
            if let refusal = group.refusal {
                newNotes.append(refusal)
                continue
            }
            guard !group.files.isEmpty else { continue }
            anchorsHashed += 1
            if !anchors.contains(group.anchor) {
                if kind == .par1 {
                    guard anchors.isEmpty else {
                        newNotes.append(
                            "All files must be in one folder — a PAR1 set records no folders. “\(CreateRequest.displayName(of: group.source))” is in a different folder and was skipped."
                        )
                        continue
                    }
                } else {
                    // Every earlier anchor lies under `currentRoot` on its disk, so the common
                    // folder of all of them and the new one is that of these two.
                    rootChecks += 1
                    let candidates: Set<String> =
                        currentRoot.map { [$0, group.anchor] } ?? [group.anchor]
                    guard let widened = Self.validRoot(for: candidates, volume: volumeOf) else {
                        newNotes.append(
                            "All files must be inside one common folder on the same disk — the recovery files are written there. “\(CreateRequest.displayName(of: group.source))” shares no such folder with the other files and was skipped."
                        )
                        continue
                    }
                    currentRoot = widened
                }
                anchors.insert(group.anchor)
            }
            for file in group.files where known.insert(file.url.path).inserted {
                newItems.append(
                    Item(
                        url: file.url, sizeBytes: file.size ?? 0, isEmpty: file.size == 0,
                        anchor: group.anchor))
                addedPaths.insert(file.url.path)
            }
        }
        notes = newNotes
        if !newItems.isEmpty { items.append(contentsOf: newItems) }
        refreshRoot()
        return items.filter { addedPaths.contains($0.url.path) }.map(\.relativePath)
    }

    /// Work counters for the tests: anchors hashed into sets, and root checks, by `apply`.
    @ObservationIgnored private(set) var anchorsHashed = 0
    @ObservationIgnored private(set) var rootChecks = 0

    /// Which disk a path is on, for the root rule (a test can stand in for the disk).
    @ObservationIgnored var volumeOf: (String) -> (any NSObjectProtocol)? = {
        CreateModel.volumeID($0)
    }

    /// The deepest folder holding every anchor, by path alone (no disk access); nil for none.
    nonisolated static func commonFolder(of anchors: Set<String>) -> String? {
        guard let first = anchors.first else { return nil }
        var common = components(first)
        for anchor in anchors.dropFirst() {
            let parts = components(anchor)
            var count = 0
            while count < common.count, count < parts.count,
                Array(common[count].utf8) == Array(parts[count].utf8)
            {
                count += 1
            }
            common = Array(common.prefix(count))
        }
        return "/" + common.joined(separator: "/")
    }

    /// The deepest folder holding every anchor, when it is a usable root: two or more levels
    /// below `/` and on the same volume as every anchor.
    nonisolated static func validRoot(
        for anchors: Set<String>,
        volume: (String) -> (any NSObjectProtocol)? = { CreateModel.volumeID($0) }
    ) -> String? {
        guard let root = commonFolder(of: anchors), components(root).count >= 2 else {
            return nil
        }
        if let rootVolume = volume(root) {
            for anchor in anchors {
                if let volume = volume(anchor), !volume.isEqual(rootVolume) { return nil }
            }
        }
        return root
    }

    private nonisolated static func components(_ path: String) -> [String] {
        PathText.parts(path)
    }

    nonisolated static func volumeID(_ path: String) -> (any NSObjectProtocol)? {
        (try? URL(fileURLWithPath: path, isDirectory: true)
            .resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier
    }

    /// Recomputes the root from the items' anchors and every item's relative path, then sorts
    /// the list Finder-style by path.
    private func refreshRoot() {
        guard !items.isEmpty,
            let rootPath =
                Self.validRoot(for: Set(items.map(\.anchor)), volume: volumeOf)
                ?? items.first?.anchor
        else {
            root = nil
            return
        }
        root = URL(fileURLWithPath: rootPath, isDirectory: true)
        let prefix = Array((rootPath.hasSuffix("/") ? rootPath : rootPath + "/").utf8)
        for index in items.indices {
            let bytes = Array(items[index].url.path.utf8)
            items[index].relativePath =
                bytes.starts(with: prefix)
                ? String(decoding: bytes.dropFirst(prefix.count), as: UTF8.self)
                : items[index].url.lastPathComponent
        }
        let keyed = items.map { (item: $0, key: OperationSession.SortKey($0.relativePath)) }
        items = keyed.sorted { OperationSession.numericAwareLess($0.key, $1.key) }.map(\.item)
    }

    /// Removes the items with these ids (the list's selection), or at these file URLs.
    public func remove(_ ids: Set<URL>) {
        let paths = Set(ids.map { Self.resolvedFileURL($0).path }).union(ids.map(\.path))
        items.removeAll { ids.contains($0.id) || paths.contains($0.url.path) }
        refreshRoot()
    }

    public func removeAll() {
        items.removeAll()
        notes = []
        refreshRoot()
    }

    // MARK: - Derived preview

    public var totalBytes: UInt64 { items.reduce(0) { $0 &+ $1.sizeBytes } }
    private var fileSizes: [UInt64] { items.map(\.sizeBytes) }

    public var effectiveBlockSize: UInt64 {
        options.effectiveBlockSize(fileSizes: fileSizes)
    }
    public var sourceBlockCount: Int {
        RecoveryMath.sourceBlockCount(fileSizes: fileSizes, blockSize: effectiveBlockSize)
    }
    public var recoveryBlockCount: Int {
        RecoveryMath.recoveryBlockCount(
            sourceBlocks: sourceBlockCount, redundancyPercent: options.redundancyPercent)
    }

    public var validationErrors: [String] {
        switch kind {
        case .par2:
            return options.validationErrors(fileSizes: fileSizes)
        case .par1:
            return par1ValidationErrors
        }
    }
    public var canCreate: Bool { !items.isEmpty && validationErrors.isEmpty && !isCollecting }

    /// The errors the window shows under its options: none while no file has been added,
    /// where the empty list already says to add some and a red line saying so too reads as
    /// a mistake made before anything was done.
    public var shownValidationErrors: [String] { items.isEmpty ? [] : validationErrors }

    /// Whether a PAR2 set will leave this staged file out because it is empty — like the par2
    /// CLI (and the original MacPAR deLuxe, which drove it): it holds no data to protect, and
    /// PAR2 readers cannot tell two empty members of one set apart. EmbeddedCreate re-checks
    /// every size at run time. PAR1 sets include empty files, as the original `par` did.
    public func leavesOut(_ item: Item) -> Bool {
        kind == .par2 && item.isEmpty
    }

    /// The staged files `leavesOut` — they stay listed but are not protected.
    public var skippedEmptyItems: [Item] { items.filter(leavesOut) }

    /// How many staged files the set will actually protect.
    public var includedItemCount: Int { items.count - skippedEmptyItems.count }

    /// The build window's quiet (non-blocking) note about `skippedEmptyItems`; nil when none.
    public var emptyFilesNote: String? {
        let skipped = skippedEmptyItems
        switch skipped.count {
        case 0:
            return nil
        case 1:
            return
                "“\(CreateRequest.displayName(skipped[0].relativePath))” is empty and will be left out — an empty file has no data for a PAR2 set to protect."
        default:
            return
                "\(skipped.count) empty files will be left out — empty files have no data for a PAR2 set to protect."
        }
    }

    /// PAR1 validation, mirroring the originals' wording (doc-01 §5.2: `WrongNumPARErr`,
    /// `WrongNumFilesPerPARErr`, `TooManyFilesForPar1Err`).
    private var par1ValidationErrors: [String] {
        var errors: [String] = []
        if items.isEmpty {
            errors.append("Add at least one file to protect.")
        }
        if items.count > 255 {
            errors.append("A PAR1 set can protect at most 255 files.")
        }
        switch par1VolumeMode {
        case .fixed:
            if !Self.par1FixedVolumeCountRange.contains(par1FixedVolumeCount) {
                errors.append("The number of recovery files must be a number between 0 and 99.")
            }
        case .byFileCount:
            if !Self.par1FilesPerVolumeRange.contains(par1FilesPerVolume) {
                errors.append("Files per recovery file must be a number between 1 and 99.")
            }
        }
        let volumes = par1VolumeCount
        if volumes > 99 {
            errors.append("A PAR1 set allows at most 99 recovery files (.p01–.p99).")
        } else if items.count + volumes > Par1RS.maxEntities {
            errors.append(
                "Files plus recovery files cannot exceed \(Par1RS.maxEntities) (a PAR1 format limit)."
            )
        }
        return errors
    }

    /// Builds the engine request for an output `.par2`/`.par` URL in the source folder.
    public func makeRequest(parFile: URL, folderBookmark: Data?) -> CreateRequest {
        CreateRequest(
            parFile: parFile, files: requestFiles(writingTo: parFile), options: options,
            folderBookmark: folderBookmark,
            par1VolumeCount: kind == .par1 ? par1VolumeCount : nil)
    }

    /// The files spelled under the `.par2`'s own folder path. The engine stores each file by
    /// cutting that path off the front of the file's, byte for byte, so the two must agree:
    /// the items hold resolved paths (`/private/var/…`), while the `.par2` may be named
    /// through another spelling of the same folder (`/var/…`, a link to it). When the
    /// `.par2`'s folder is not the root, the items go as they are and the engine refuses.
    private func requestFiles(writingTo parFile: URL) -> [URL] {
        let output = parFile.deletingLastPathComponent()
        guard let root, output.path != root.path,
            let outputReal = SetMemberPaths.realPath(output.path),
            outputReal == SetMemberPaths.realPath(root.path)
        else { return items.map(\.url) }
        let base = output.path.hasSuffix("/") ? output.path : output.path + "/"
        return items.map { URL(fileURLWithPath: base + $0.relativePath) }
    }
}
