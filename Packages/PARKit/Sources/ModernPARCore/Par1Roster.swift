import Foundation

/// The file list a PAR1 set is checked and repaired by, and where it came from.
///
/// The control hash is the only check that covers the names (the set hash covers just the
/// protected files' checksums), so a damaged file's list is never used to rename or rebuild
/// anything. When the opened file is damaged — its control hash fails, or its list cannot
/// even be read — the list comes from the set's other files that are intact, provided they
/// all agree. With none (or with intact files that disagree), the list is used for checking
/// only.
public struct Par1ResolvedSet: Sendable {
    /// The opened file.
    public let anchor: URL
    /// The roster to use: the anchor's own, or an intact sibling's.
    public let archive: Par1Archive
    /// The file the roster was read from.
    public let rosterSource: URL
    /// False when the roster may be garbled: files are checked against it, but nothing is
    /// renamed or rebuilt by its names.
    public let namesTrusted: Bool
    /// Plain sentences for the log saying where the file list came from and why, when it
    /// was not simply the opened file's.
    public let notes: [String]

    /// Every file of the folder that carries this set's hash, as one read found it (the
    /// anchor included). Complete only when the resolve was asked to inspect every member.
    let members: [Par1Roster.Member]
}

public enum Par1Roster {
    struct Member {
        let url: URL
        let inspection: Par1Parser.Inspection
    }

    /// The file list to show and check for the PAR1 file at `anchor`. Reads the other files
    /// of the set only when the anchor is damaged. Throws the anchor's own parse error when
    /// it cannot be read and no intact file of the set can stand in for it.
    public static func resolve(anchor: URL) throws -> Par1ResolvedSet {
        try resolve(anchor: anchor, inspectingAllMembers: false)
    }

    /// As `resolve(anchor:)`; with `inspectingAllMembers`, every file of the set in the folder
    /// is read (once) whatever the anchor's state, so the engine can find its volumes from
    /// the same reads.
    static func resolve(anchor: URL, inspectingAllMembers: Bool) throws -> Par1ResolvedSet {
        // Header errors (not PAR1, cut short, another version) leave no set to go by.
        guard let anchorInspection = try Par1Parser.inspect(fileURL: anchor) else {
            throw Par1Parser.ParseError.notPar1
        }
        let anchorArchive = try? anchorInspection.archive.get()
        let anchorIntact = anchorArchive != nil && anchorInspection.controlHashVerified
        let name = anchor.lastPathComponent

        var members = [Member(url: anchor, inspection: anchorInspection)]
        if inspectingAllMembers || !anchorIntact {
            members += siblings(of: anchor, setHash: anchorInspection.setHash)
        }
        func resolved(
            _ archive: Par1Archive, from source: URL, trusted: Bool, notes: [String]
        ) -> Par1ResolvedSet {
            Par1ResolvedSet(
                anchor: anchor, archive: archive, rosterSource: source, namesTrusted: trusted,
                notes: notes, members: members)
        }
        if let anchorArchive, anchorIntact {
            return resolved(anchorArchive, from: anchor, trusted: true, notes: [])
        }

        // Intact siblings: control hash and set hash verify, list read. Index first, then
        // volumes by number.
        let intact = members.dropFirst().compactMap { member -> (URL, Par1Archive)? in
            guard member.inspection.controlHashVerified,
                case .success(let archive) = member.inspection.archive, archive.setHashVerified
            else { return nil }
            return (member.url, archive)
        }.sorted { $0.1.volumeNumber < $1.1.volumeNumber }

        if let (sourceURL, sibling) = intact.first {
            let disagreeing = intact.dropFirst().filter { !sameRoster($0.1, sibling) }
            guard disagreeing.isEmpty else {
                let others = ([sourceURL] + disagreeing.map(\.0)).map(\.lastPathComponent.par1Shown)
                return resolved(
                    sibling, from: sourceURL, trusted: false,
                    notes: [
                        "\(name.par1Shown) is damaged, and the intact files of the set (\(others.joined(separator: ", "))) do not list the same files, so the file names cannot be trusted. Files are checked, but none will be renamed or rebuilt."
                    ])
            }
            var notes: [String]
            switch anchorInspection.archive {
            case .failure(let error):
                notes = [
                    "\(name.par1Shown) is damaged (\(error)); the file list was read from \(sourceURL.lastPathComponent.par1Shown) instead."
                ]
            case .success(let damaged):
                notes = [
                    "\(name.par1Shown) is damaged; its file list was read from \(sourceURL.lastPathComponent.par1Shown) instead."
                ]
                let differing = differingNames(damaged, sibling)
                if !differing.isEmpty {
                    notes.append(
                        "\(sourceURL.lastPathComponent.par1Shown) names \(differing.map { "“\($0.par1Shown)”" }.joined(separator: ", ")), which \(name.par1Shown) lists differently."
                    )
                }
            }
            return resolved(sibling, from: sourceURL, trusted: true, notes: notes)
        }

        switch anchorInspection.archive {
        case .failure(let error):
            throw error
        case .success(let damaged):
            let note =
                damaged.setHashVerified
                ? "\(name.par1Shown) is damaged and no other file of the set is intact, so the file names it lists cannot be trusted. Files are checked, but none will be renamed or rebuilt."
                : "The PAR file's control hash does not match — the file is damaged."
            return resolved(damaged, from: anchor, trusted: false, notes: [note])
        }
    }

    /// The other PAR1 files in the anchor's folder that carry `setHash`, each read once;
    /// files of other sets are passed over after their header.
    private static func siblings(of anchor: URL, setHash: MD5Digest) -> [Member] {
        let folder = anchor.deletingLastPathComponent()
        let urls =
            (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
        return urls.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { url in
            guard url.lastPathComponent != anchor.lastPathComponent, isParArtifact(url),
                (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                let inspection = try? Par1Parser.inspect(fileURL: url, expectedSetHash: setHash)
            else { return nil }
            return Member(url: url, inspection: inspection)
        }
    }

    /// Index and volumes carry the identical file list; status bits other than "in the
    /// parity set" may differ between tools.
    private static func sameRoster(_ a: Par1Archive, _ b: Par1Archive) -> Bool {
        a.files.count == b.files.count
            && zip(a.files, b.files).allSatisfy {
                $0.name == $1.name && $0.fileMD5 == $1.fileMD5 && $0.fileSize == $1.fileSize
                    && $0.isInParitySet == $1.isInParitySet
            }
    }

    /// The names in `sibling`'s list that the damaged list gives differently, entry by entry.
    private static func differingNames(_ damaged: Par1Archive, _ sibling: Par1Archive) -> [String] {
        guard damaged.files.count == sibling.files.count else {
            return sibling.files.map(\.name)
        }
        return zip(damaged.files, sibling.files).filter { $0.name != $1.name }.map(\.1.name)
    }

    /// `.par`, `.pNN`, `.qNN` — PAR1 artifacts never count as data-file rename candidates.
    static func isParArtifact(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext == "par" { return true }
        guard ext.count == 3, let first = ext.first, first == "p" || first == "q" else {
            return false
        }
        return ext.dropFirst().allSatisfy(\.isNumber)
    }
}
