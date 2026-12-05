import Foundation

/// Finds a set's PAR files on disk, for `AutoDeletePnn`. The parser often runs before the
/// folder grant exists — a sandboxed open can read the opened file but not list its folder —
/// so `ParSet.parFiles` may hold only the anchor, and sweeping just that would leave every
/// recovery volume behind. Siblings are claimed only on strong evidence; every candidate,
/// read by the parser or not, must be a plain file whose header names the set. (doc-01 §5.1;
/// GitHub issue #3 review)
public enum ParSetMembers {
    /// The set's PAR files. Always: the files the parser read that are still plain PAR files
    /// of this set. Siblings in their folder join only when the parser VERIFIED the set id
    /// (a header is trivial to forge, and PAR1 sets over identical files share a hash) and the
    /// sibling carries the opened file's base name. Call inside the folder's security scope.
    public static func files(of set: ParSet) -> [URL] {
        var result: [URL] = []
        var seen = Set<String>()
        func add(_ url: URL) {
            guard isMember(url, of: set),
                seen.insert(url.standardizedFileURL.path).inserted
            else { return }
            result.append(url)
        }
        set.parFiles.forEach(add)
        guard set.setIdentifierVerified, set.setIdentifier != nil, set.baseName != nil,
            let folder = set.parFiles.first?.deletingLastPathComponent(),
            let siblings = try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        else { return result }
        for url in siblings.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        where hasSetBaseName(url, set) {
            add(url)
        }
        return result
    }

    /// A plain file (never a symlink, folder or device), with a PAR name for the set's kind,
    /// whose header carries the set's id — or, for a set with no known id, the right magic.
    static func isMember(_ url: URL, of set: ParSet) -> Bool {
        guard isPlainFile(url) else { return false }
        switch set.kind {
        case .par2:
            guard url.pathExtension.lowercased() == "par2" else { return false }
            return headerMatches(
                url, magic: Par2Parser.packetMagic, idOffset: 32, id: set.setIdentifier)
        case .par1:
            guard isPar1FileName(url) else { return false }
            return headerMatches(
                url, magic: Par1Parser.magic, idOffset: 0x20, id: set.setIdentifier)
        }
    }

    /// Whether `url` is named like a file of the set that was opened: `base.par2` /
    /// `base.volX+Y.par2` for PAR2, `base.par` / `base.pNN` / `base.qNN` for PAR1.
    static func hasSetBaseName(_ url: URL, _ set: ParSet) -> Bool {
        guard let base = set.baseName else { return false }
        let name: String?
        switch set.kind {
        case .par2: name = Par2VolumeName.parse(filename: url.lastPathComponent)?.baseName
        case .par1: name = isPar1FileName(url) ? url.deletingPathExtension().lastPathComponent : nil
        }
        guard let name else { return false }
        return name.precomposedStringWithCanonicalMapping
            == base.precomposedStringWithCanonicalMapping
    }

    /// `.par`, `.pNN`, `.qNN` (volumes past 99) — the PAR1 file names.
    static func isPar1FileName(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext == "par" { return true }
        guard ext.count == 3, let first = ext.first, first == "p" || first == "q" else {
            return false
        }
        return ext.dropFirst().allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// A regular file reached without following a symlink at its own path.
    private static func isPlainFile(_ url: URL) -> Bool {
        guard
            let values = try? url.resourceValues(forKeys: [
                .isRegularFileKey, .isSymbolicLinkKey,
            ])
        else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }

    /// Whether the file starts with `magic` and, when `id` is known, carries it at `idOffset`.
    private static func headerMatches(
        _ url: URL, magic: Data, idOffset: Int, id: MD5Digest?
    ) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let raw = try? handle.read(upToCount: idOffset + 16), raw.count == idOffset + 16
        else { return false }
        let bytes = Data(raw)
        guard bytes.prefix(magic.count) == magic else { return false }
        guard let id else { return true }
        return MD5Digest(bytes: bytes.subdata(in: idOffset..<(idOffset + 16))) == id
    }
}
