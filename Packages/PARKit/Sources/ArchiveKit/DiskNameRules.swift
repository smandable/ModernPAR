import Foundation

/// How the destination's disk compares and accepts names, as far as the RAR output plan needs
/// to know before anything is written.
struct DiskNameRules: Sendable, Equatable {
    /// Names that differ only in letter case are different names here. Trusted only from a
    /// local disk of a format that can be case-sensitive (APFS, Mac OS Extended): a network
    /// share can report it wrongly (an SMB share of a Windows disk may say case-sensitive and
    /// still treat `Makefile` and `makefile` as one name), so anything else is taken to be
    /// case-blind, which at worst renames a twin it did not have to.
    var caseSensitive = false
    /// The disk may refuse, or quietly change, names a Windows disk does not allow: `?`, `*`,
    /// `<`, `>`, `|`, `"`, `:`, `\`, control characters, or a trailing dot or space. The plan
    /// then writes such a name with `_` in their place (as UnRAR's own fallback did), so the
    /// entry still arrives, under a name reserved for it. The Mac's own drivers for APFS, Mac
    /// OS Extended, exFAT and FAT accept every such name and keep `a.` and `a` apart; a
    /// network share, another format or a disk that cannot be read gets the safe names.
    var windowsSafeNames = false

    /// A local Mac disk that is case-blind: what the tests use, whatever disk they run on.
    static let caseBlind = DiskNameRules()

    /// The rules for the disk holding `folder`.
    static func of(_ folder: URL) -> DiskNameRules {
        var info = statfs()
        guard statfs(folder.path, &info) == 0 else {
            return DiskNameRules(caseSensitive: false, windowsSafeNames: true)
        }
        let format = withUnsafeBytes(of: info.f_fstypename) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        let reportsCaseSensitive =
            (try? folder.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?
            .volumeSupportsCaseSensitiveNames ?? false
        return rules(
            format: format, isLocal: info.f_flags & UInt32(MNT_LOCAL) != 0,
            reportsCaseSensitive: reportsCaseSensitive)
    }

    /// The rules for a disk of `format` (statfs's `f_fstypename`).
    static func rules(format: String, isLocal: Bool, reportsCaseSensitive: Bool) -> DiskNameRules {
        let macFormat = isLocal && (format == "apfs" || format == "hfs")
        let acceptsAnyName = isLocal && ["apfs", "hfs", "exfat", "msdos"].contains(format)
        return DiskNameRules(
            caseSensitive: macFormat && reportsCaseSensitive, windowsSafeNames: !acceptsAnyName)
    }

    /// `part` (one name, no `/`) as written on a disk that needs Windows-safe names.
    static func windowsSafe(_ part: some StringProtocol) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in part.unicodeScalars {
            let refused = scalar.value < 0x20 || "?*<>|\":\\".unicodeScalars.contains(scalar)
            scalars.append(refused ? "_" : scalar)
        }
        if let last = scalars.last, last == "." || last == " " {
            scalars.removeLast()
            scalars.append("_")
        }
        return String(scalars)
    }
}
