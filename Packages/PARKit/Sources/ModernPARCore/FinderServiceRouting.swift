import Foundation

/// Decides what the two Finder services (Services / Quick Actions menu; `NSServices` in the
/// app's Info.plist) do with a selection. Pure — the AppKit provider in ModernPARUI reads the
/// pasteboard and hands the result to the same broker Finder open-with uses. (GitHub issue #1)
public enum FinderServiceRouting {
    /// Why a service invocation did nothing. The message goes back to AppKit as the
    /// service's error string.
    public enum Rejection: Error, Equatable, Sendable {
        /// The pasteboard carried no file URLs.
        case noFiles
        /// None of the selected items is a PAR set, an archive or a folder.
        case nothingToVerify

        public var message: String {
            switch self {
            case .noFiles:
                return "ModernPAR received no files from the selection."
            case .nothingToVerify:
                return
                    "None of the selected items is a PAR set, a RAR or zip archive, or a folder."
            }
        }
    }

    /// "Verify or Extract with ModernPAR": the items Finder open-with would accept — folders,
    /// PAR2/PAR1 files and RAR/zip archives — each going down the open-with path. Other
    /// files in a mixed selection are left out. Several volumes of ONE set collapse to a
    /// single item (the index `.par2`, the `.par`, the lowest RAR volume), so selecting a
    /// whole set opens one window rather than one per volume; the engines find the rest of
    /// the set themselves. Order follows the selection.
    public static func verifyTargets(
        from urls: [URL], isDirectory: (URL) -> Bool = FinderServiceRouting.isDirectory
    ) -> Result<[URL], Rejection> {
        guard !urls.isEmpty else { return .failure(.noFiles) }
        var groups: [String: [URL]] = [:]
        var order: [String] = []
        for url in urls {
            guard let key = groupKey(for: url, isDirectory: isDirectory) else { continue }
            if groups[key] == nil {
                order.append(key)
                groups[key] = []
            }
            if !groups[key, default: []].contains(where: { sameFile($0, url) }) {
                groups[key, default: []].append(url)
            }
        }
        let targets = order.compactMap { groups[$0].flatMap(representative) }
        return targets.isEmpty ? .failure(.nothingToVerify) : .success(targets)
    }

    /// "Create PAR2 Set with ModernPAR": every selected item, exactly as a drag-and-drop of
    /// the same selection onto a create window would deliver them — `CreateModel.add` then
    /// applies the one-folder rule and the one-level folder expansion (with its notes).
    /// Only exact duplicates are dropped.
    public static func createSources(from urls: [URL]) -> Result<[URL], Rejection> {
        var sources: [URL] = []
        for url in urls where !sources.contains(where: { sameFile($0, url) }) {
            sources.append(url)
        }
        return sources.isEmpty ? .failure(.noFiles) : .success(sources)
    }

    /// File URLs from the plain values a services pasteboard carries: `public.file-url`
    /// strings (one per item) and the legacy `NSFilenamesPboardType` path list. File URLs
    /// win when both are present (Finder writes both for the same selection); anything that
    /// is not a file URL is ignored.
    public static func fileURLs(fileURLStrings: [String], legacyPaths: [String]) -> [URL] {
        var urls: [URL] = fileURLStrings.compactMap { string in
            guard let url = URL(string: string), url.isFileURL else { return nil }
            return url
        }
        if urls.isEmpty {
            urls = legacyPaths.filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: $0) }
        }
        var unique: [URL] = []
        for url in urls where !unique.contains(where: { sameFile($0, url) }) {
            unique.append(url)
        }
        return unique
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
        if ArchiveFileTypes.isZipArchive(url) {
            return "zip:" + url.standardizedFileURL.path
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
    /// with the lowest exponent), the PAR1 `.par` (else the lowest `.pNN`), or the RAR file
    /// that sorts first (`.rar` before `.r00`, `part1` before `part10`).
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
        return Rank(tier: 1, number: Int(ext.dropFirst()) ?? .max, name: name)
    }

    private static func sameFile(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.standardizedFileURL.path == rhs.standardizedFileURL.path
    }
}
