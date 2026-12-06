import Foundation

/// Decides what the two Finder services (Services / Quick Actions menu; `NSServices` in the
/// app's Info.plist) do with a selection. Pure — the AppKit provider in ModernPARUI reads the
/// pasteboard and hands the result to the same broker Finder open-with uses. (GitHub issue #1)
public enum FinderServiceRouting {
    /// The most items one service call accepts. Finder hands over the whole selection at
    /// once and the routing runs on the main thread, so a runaway selection (a Select All in
    /// a huge folder) is refused with a clear message instead of beach-balling the app.
    public static let maxItems = 1000

    /// Why a service invocation did nothing. The message goes back to AppKit as the
    /// service's error string.
    public enum Rejection: Error, Equatable, Sendable {
        /// The pasteboard carried no file URLs.
        case noFiles
        /// None of the selected items is a PAR set, a checksum file, an archive or a folder.
        case nothingToVerify
        /// More than `maxItems` items were selected.
        case tooManyItems(Int)

        public var message: String {
            switch self {
            case .noFiles:
                return "ModernPAR received no files from the selection."
            case .nothingToVerify:
                return
                    "None of the selected items is a PAR set, an SFV or MD5 checksum file, a RAR, zip or 7z archive, or a folder."
            case .tooManyItems(let count):
                return
                    "ModernPAR's Finder services take at most \(maxItems.formatted()) items at a time, and \(count.formatted()) were selected. Select fewer items, or select the folder that holds them."
            }
        }
    }

    /// "Verify or Extract with ModernPAR": the items Finder open-with would accept — folders,
    /// PAR2/PAR1 files, SFV/MD5 checksum files and RAR/zip/7z archives — each going down the
    /// open-with path. Other
    /// files in a mixed selection are left out. Several volumes of ONE set collapse to a
    /// single item (the index `.par2`, the `.par`, the lowest RAR or 7z volume), so selecting a
    /// whole set opens one window rather than one per volume; the engines find the rest of
    /// the set themselves. Order follows the selection.
    public static func verifyTargets(
        from urls: [URL], isDirectory: (URL) -> Bool = FinderServiceRouting.isDirectory
    ) -> Result<[URL], Rejection> {
        if let rejection = sizeRejection(urls) { return .failure(rejection) }
        var groups: [String: [URL]] = [:]
        var order: [String] = []
        for url in unique(urls) {
            guard let key = groupKey(for: url, isDirectory: isDirectory) else { continue }
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(url)
        }
        let targets = order.compactMap { groups[$0].flatMap(representative) }
        return targets.isEmpty ? .failure(.nothingToVerify) : .success(targets)
    }

    /// What one open delivers: each set's items collapsed to the one `verifyTargets` would
    /// pick, everything else as it is, in order. Unlike `verifyTargets` nothing is left out.
    public static func collapsingSets(
        _ urls: [URL], isDirectory: (URL) -> Bool = FinderServiceRouting.isDirectory
    ) -> [URL] {
        var groups: [String: [URL]] = [:]
        var order: [String] = []
        for url in unique(urls) {
            let key = openKey(for: url, isDirectory: isDirectory)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(url)
        }
        return order.compactMap { groups[$0].flatMap(representative) }
    }

    /// The set an opened item belongs to (its folder and set name, as `verifyTargets` groups
    /// a selection), or for anything that is not part of a set, the item itself.
    public static func openKey(
        for url: URL, isDirectory: (URL) -> Bool = FinderServiceRouting.isDirectory
    ) -> String {
        groupKey(for: url, isDirectory: isDirectory) ?? "item:" + url.standardizedFileURL.path
    }

    /// "Create PAR2 Set with ModernPAR": every selected item, exactly as a drag-and-drop of
    /// the same selection onto a create window would deliver them — `CreateModel` then walks
    /// selected folders and applies the common-folder rule (with its notes).
    /// Only exact duplicates are dropped.
    public static func createSources(from urls: [URL]) -> Result<[URL], Rejection> {
        if let rejection = sizeRejection(urls) { return .failure(rejection) }
        return .success(unique(urls))
    }

    /// The PAR sets among `files` (all in one folder, as `FolderSetScanner` lists them): one
    /// representative per set, chosen exactly as `verifyTargets` chooses for a selection — the
    /// index `.par2`, else its lowest volume; the `.par`, else the lowest `.pNN`. PAR2 sets
    /// come before PAR1 sets (a folder-open always preferred PAR2), each kind in name order.
    /// Archives and other files are not sets and are left out.
    public static func parSetRepresentatives(_ files: [URL]) -> [URL] {
        var groups: [String: [URL]] = [:]
        for url in files {
            guard let key = groupKey(for: url, isDirectory: { _ in false }),
                key.hasPrefix("par2:") || key.hasPrefix("par1:")
            else { continue }
            groups[key, default: []].append(url)
        }
        return groups.sorted { lhs, rhs in
            let lhsPar2 = lhs.key.hasPrefix("par2:")
            let rhsPar2 = rhs.key.hasPrefix("par2:")
            if lhsPar2 != rhsPar2 { return lhsPar2 }
            return lhs.key.localizedStandardCompare(rhs.key) == .orderedAscending
        }.compactMap { representative(of: $0.value) }
    }

    /// Which PAR set `url` belongs to (its folder and set name), so a selected volume and a
    /// set found by scanning its folder count as one; nil for anything that is not a PAR file.
    public static func parSetKey(for url: URL) -> String? {
        guard let key = groupKey(for: url, isDirectory: { _ in false }),
            key.hasPrefix("par2:") || key.hasPrefix("par1:")
        else { return nil }
        return key
    }

    /// The selection's file URLs, from the URLs read off a services pasteboard (Finder writes
    /// one `public.file-url` item per selected item) with the legacy `NSFilenamesPboardType`
    /// path list as a fallback when no URL could be read. File-reference URLs
    /// (`file:///.file/id=…`) are resolved to path URLs first — the routing goes by names and
    /// extensions, which a reference URL does not carry. Non-file URLs, unresolvable
    /// references and duplicates are dropped.
    public static func fileURLs(_ urls: [URL], legacyPaths: [String]) -> [URL] {
        var resolved = urls.compactMap(pathURL)
        if resolved.isEmpty {
            resolved = legacyPaths.filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: $0) }
        }
        return unique(resolved)
    }

    /// A path-based file URL for `url`: itself, or a file-reference URL's current path; nil
    /// for non-file URLs and references whose file is gone.
    static func pathURL(_ url: URL) -> URL? {
        guard url.isFileURL else { return nil }
        let nsURL = url as NSURL
        guard nsURL.isFileReferenceURL() else { return url }
        return nsURL.filePathURL
    }

    private static func sizeRejection(_ urls: [URL]) -> Rejection? {
        if urls.isEmpty { return .noFiles }
        if urls.count > maxItems { return .tooManyItems(urls.count) }
        return nil
    }

    /// Order-preserving de-duplication by standardized path, computed once per URL.
    private static func unique(_ urls: [URL]) -> [URL] {
        var seen: Set<String> = []
        return urls.filter { seen.insert($0.standardizedFileURL.path).inserted }
    }

    public static func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }

    // MARK: - Grouping

    /// Items sharing a key are volumes of one set; nil = not something verify handles.
    private static func groupKey(for url: URL, isDirectory: (URL) -> Bool) -> String? {
        let folder = url.deletingLastPathComponent().standardizedFileURL.path
        let name = url.lastPathComponent
        if isDirectory(url) { return "dir:" + url.standardizedFileURL.path }
        if let par2 = Par2VolumeName.parse(filename: name) {
            return "par2:\(folder)/\(par2.baseName)"
        }
        let ext = url.pathExtension.lowercased()
        let stem = (name as NSString).deletingPathExtension
        if ext == "par" || isPar1VolumeExtension(ext) {
            return "par1:\(folder)/\(stem)"
        }
        if ChecksumFormat(fileExtension: ext) != nil {
            return "sum:" + url.standardizedFileURL.path
        }
        if ArchiveFileTypes.isZipArchive(url) {
            return "zip:" + url.standardizedFileURL.path
        }
        // name.7z.NNN volumes group as one set; a plain .7z and a sniffed bare name.001
        // stand alone. Checked before RAR, whose .001 sniff a 7z split never passes.
        if ArchiveFileTypes.is7zArchive(url) {
            if ext != "7z", (stem as NSString).pathExtension.lowercased() == "7z" {
                return "7z:\(folder)/\(stem.lowercased())"
            }
            return "7z-other:" + url.standardizedFileURL.path
        }
        if ArchiveFileTypes.isRARArchive(url) {
            // name.partN.rar → name; name.rar / name.rNN → name. Numeric splits (.001) and
            // SFX .exe stay on their own: only their first piece sniffs as RAR anyway.
            let isOldStyleVolume =
                ext.count == 3 && ext.first.map { $0 >= "r" && $0 <= "z" } == true
                && ext.dropFirst().allSatisfy(\.isNumber)
            if ext == "rar" || isOldStyleVolume {
                return "rar:\(folder)/\(rarSetStem(stem))"
            }
            return "rar-other:" + url.standardizedFileURL.path
        }
        return nil
    }

    /// Strips a `.partN` suffix from a RAR file's stem.
    private static func rarSetStem(_ stem: String) -> String {
        guard
            let range = stem.range(
                of: #"\.part\d+$"#, options: [.regularExpression, .caseInsensitive])
        else { return stem }
        return String(stem[..<range.lowerBound])
    }

    private static func isPar1VolumeExtension(_ ext: String) -> Bool {
        ext.count == 3 && ext.first == "p" && ext.dropFirst().allSatisfy(\.isNumber)
    }

    /// The one item of a group that goes down the open path: the PAR2 index (else the volume
    /// with the lowest exponent), the PAR1 `.par` (else the lowest `.pNN`), the RAR file
    /// that sorts first (`.rar` before `.r00`, `part1` before `part10`), or the lowest 7z
    /// volume (`.001`).
    private static func representative(of group: [URL]) -> URL? {
        guard group.count > 1 else { return group.first }
        return group.min { lhs, rhs in rank(lhs) < rank(rhs) }
    }

    private struct Rank: Comparable {
        let tier: Int
        let number: Int
        let name: String
        static func < (lhs: Rank, rhs: Rank) -> Bool {
            if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
            if lhs.number != rhs.number { return lhs.number < rhs.number }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    private static func rank(_ url: URL) -> Rank {
        let name = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        if let par2 = Par2VolumeName.parse(filename: name) {
            switch par2.role {
            case .index: return Rank(tier: 0, number: 0, name: name)
            case .volume(let first, _): return Rank(tier: 1, number: first, name: name)
            }
        }
        if ext == "par" || ext == "rar" { return Rank(tier: 0, number: 0, name: name) }
        if ext.count == 3, ext.allSatisfy(\.isNumber) {
            return Rank(tier: 1, number: Int(ext) ?? .max, name: name)
        }
        return Rank(tier: 1, number: Int(ext.dropFirst()) ?? .max, name: name)
    }
}
