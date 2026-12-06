import Foundation

/// How the destination's disk compares names, as far as the RAR output plan needs to know
/// before anything is written.
struct DiskNameRules: Sendable, Equatable {
    /// Names that differ only in letter case are different names here. Trusted only from a
    /// local disk of a format that can be case-sensitive (APFS, Mac OS Extended): a network
    /// share can report it wrongly (an SMB share of a Windows disk may say case-sensitive and
    /// still treat `Makefile` and `makefile` as one name), so anything else is taken to be
    /// case-blind, which at worst renames a twin it did not have to.
    var caseSensitive = false

    /// A local Mac disk that is case-blind: what the tests use, whatever disk they run on.
    static let caseBlind = DiskNameRules()

    /// The rules for the disk holding `folder`.
    static func of(_ folder: URL) -> DiskNameRules {
        var info = statfs()
        guard statfs(folder.path, &info) == 0 else { return DiskNameRules() }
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
        return DiskNameRules(caseSensitive: macFormat && reportsCaseSensitive)
    }
}
