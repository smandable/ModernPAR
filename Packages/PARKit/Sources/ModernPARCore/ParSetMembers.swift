import Foundation

/// Finds a set's PAR files on disk, for `AutoDeletePnn`. The parser often runs before the
/// folder grant exists — a sandboxed open can read the opened file but not list its folder —
/// so `ParSet.parFiles` may hold only the anchor. Sweeping just that would leave every
/// recovery volume behind. Membership is read from each candidate's header, so a file from
/// another set in the same folder is never touched. (doc-01 §5.1)
public enum ParSetMembers {
    /// The set's PAR files: the ones the parser read plus every file in their folder whose
    /// header names the same set. Call inside the folder's security scope.
    public static func files(of set: ParSet) -> [URL] {
        var result: [URL] = []
        var seen = Set<String>()
        func add(_ url: URL) {
            if seen.insert(url.standardizedFileURL.path).inserted { result.append(url) }
        }
        set.parFiles.forEach(add)
        guard let identifier = set.setIdentifier,
            let folder = set.parFiles.first?.deletingLastPathComponent(),
            let siblings = try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: nil)
        else { return result }
        for url in siblings.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        where belongs(url, to: identifier, kind: set.kind) {
            add(url)
        }
        return result
    }

    /// Whether `url` is a PAR file of the set `identifier` names: the right extension, and a
    /// header carrying that set's id (PAR2: the first packet's Recovery Set ID; PAR1: the set
    /// hash). Reads only the header.
    public static func belongs(_ url: URL, to identifier: MD5Digest, kind: ParKind) -> Bool {
        switch kind {
        case .par2:
            guard url.pathExtension.lowercased() == "par2" else { return false }
            return header(of: url, magic: Par2Parser.packetMagic, idOffset: 32) == identifier
        case .par1:
            guard isPar1FileName(url) else { return false }
            return header(of: url, magic: Par1Parser.magic, idOffset: 0x20) == identifier
        }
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

    /// The 16-byte id at `idOffset`, when the file starts with `magic`.
    private static func header(of url: URL, magic: Data, idOffset: Int) -> MD5Digest? {
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
        guard values?.isRegularFile == true,
            let handle = try? FileHandle(forReadingFrom: url)
        else { return nil }
        defer { try? handle.close() }
        guard let raw = try? handle.read(upToCount: idOffset + 16), raw.count == idOffset + 16
        else { return nil }
        let bytes = Data(raw)
        guard bytes.prefix(magic.count) == magic else { return nil }
        return MD5Digest(bytes: bytes.subdata(in: idOffset..<(idOffset + 16)))
    }
}
