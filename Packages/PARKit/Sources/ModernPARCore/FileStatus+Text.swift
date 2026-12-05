import Foundation

/// A file's status in words — what VoiceOver says for the status icon and what its tooltip
/// shows, so screen and speech agree. The wording follows the original's status catalog
/// (doc-01 §2.2: OK / bad checksum / missing / recoverable / recovered / not in set).
extension FileStatus {
    public var statusText: String {
        switch self {
        case .pending: return "Not checked yet"
        case .checking: return "Checking"
        case .ok: return "OK"
        case .recoverableMissing: return "Missing, recoverable"
        case .recoverableCorrupt: return "Bad checksum, recoverable"
        case .unrecoverableMissing: return "Missing, cannot be recovered"
        case .unrecoverableCorrupt: return "Bad checksum, cannot be recovered"
        case .recovered: return "Recovered"
        case .renamed(let from):
            return from.isEmpty ? "OK after renaming" : "OK after renaming from \(from)"
        case .notInSet: return "Not in the recovery set"
        case .possibleError: return "Possible error, might be recoverable"
        }
    }
}

extension StatusIcon {
    /// The icon's meaning in words, for places that show only the icon category.
    public var statusText: String {
        switch self {
        case .neutral: return "Not checked yet"
        case .ok: return "OK"
        case .recoverable: return "Recoverable"
        case .error: return "Cannot be recovered"
        case .notInVolumeSet: return "Not in the recovery set"
        }
    }
}

extension FileEntry {
    /// The Blocks needed column as VoiceOver says it: "1 block needed" / "12 blocks needed".
    public static func blocksNeededText(_ count: Int) -> String {
        count == 1 ? "1 block needed" : "\(count.formatted()) blocks needed"
    }
}
