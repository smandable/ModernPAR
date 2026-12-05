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

/// What a window's file list holds: a recovery set's files, an archive's entries during
/// (and after) an extraction, or the files a checksum file (SFV, MD5) lists. The extractors
/// reuse the file statuses with their own meanings — `.notInSet` is a skipped entry,
/// `.unrecoverableCorrupt` a failed one (damage or a wrong password), `.checking` the entry
/// being extracted — and so does the checksum check (nothing is ever recoverable there:
/// `.possibleError` is a file that could not be read, `.notInSet` one never read because
/// its name leads outside the folder), so the words differ.
public enum FileListKind: Sendable, Hashable {
    case recoverySet
    case archive
    case checksumList
}

extension FileStatus {
    /// The status in words for a list of `kind`.
    public func statusText(in kind: FileListKind) -> String {
        switch kind {
        case .recoverySet: return statusText
        case .archive: return archiveStatusText
        case .checksumList: return checksumStatusText
        }
    }

    private var archiveStatusText: String {
        switch self {
        case .pending: return "Not extracted yet"
        case .checking: return "Extracting"
        case .ok: return "Extracted"
        case .notInSet: return "Skipped"
        case .unrecoverableCorrupt, .unrecoverableMissing: return "Could not be extracted"
        // Never set by an extractor.
        case .recoverableMissing, .recoverableCorrupt, .recovered, .renamed, .possibleError:
            return statusText
        }
    }

    private var checksumStatusText: String {
        switch self {
        case .pending: return "Not checked yet"
        case .checking: return "Checking"
        case .ok: return "OK"
        case .unrecoverableCorrupt: return "Bad checksum"
        case .unrecoverableMissing: return "Missing"
        case .possibleError: return "Could not be read"
        case .notInSet: return "Not checked, the name leads outside the folder"
        // Never set by the checksum check.
        case .recoverableMissing, .recoverableCorrupt, .recovered, .renamed:
            return statusText
        }
    }
}

extension FileListKind {
    /// How VoiceOver names the list.
    public var listLabel: String {
        switch self {
        case .recoverySet: return "Files in the set"
        case .archive: return "Files in the archive"
        case .checksumList: return "Files in the checksum file"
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
