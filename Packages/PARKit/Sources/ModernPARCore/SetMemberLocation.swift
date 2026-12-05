import Foundation

extension FileStatus {
    /// The file is not on disk under its own name, so there is nothing to show in Finder or
    /// preview.
    public var isMissingFromDisk: Bool {
        switch self {
        case .recoverableMissing, .unrecoverableMissing:
            return true
        case .pending, .checking, .ok, .recoverableCorrupt, .unrecoverableCorrupt, .recovered,
            .renamed, .notInSet, .possibleError:
            return false
        }
    }
}

/// Where a set member lives on disk.
public enum SetMemberLocation {
    /// The URL of the member named `name` inside the set's folder. A PAR2 name may carry
    /// subfolders; a name that would lead outside the folder (`../x`) gets nil — names come
    /// from untrusted packet data.
    public static func url(ofMember name: String, inSetFolder folder: URL) -> URL? {
        guard !name.isEmpty else { return nil }
        let base = folder.standardizedFileURL
        let candidate = base.appendingPathComponent(name).standardizedFileURL
        let basePath = base.path.hasSuffix("/") ? base.path : base.path + "/"
        guard candidate.path.hasPrefix(basePath), candidate.path.count > basePath.count else {
            return nil
        }
        return candidate
    }
}
