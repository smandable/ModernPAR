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
    /// subfolders (`Disc 1/track.flac`); a name that would lead outside the folder (`../x`),
    /// or that reaches a file outside it through a symbolic link, gets nil — names come from
    /// untrusted packet data, and Finder or Quick Look must only ever be handed the set's own
    /// files. A member that is not on disk keeps its URL: callers check that it exists.
    public static func url(ofMember name: String, inSetFolder folder: URL) -> URL? {
        guard !name.isEmpty else { return nil }
        let base = folder.standardizedFileURL
        let candidate = base.appendingPathComponent(name).standardizedFileURL
        // Byte for byte, so a folder whose name starts with a combining mark is inside.
        guard SetMemberPaths.isInside(candidate.path, base.path, allowingRoot: false) else {
            return nil
        }
        if let real = SetMemberPaths.realPath(candidate.path),
            let baseReal = SetMemberPaths.realPath(base.path),
            !SetMemberPaths.isInside(real, baseReal, allowingRoot: false)
        {
            return nil
        }
        return candidate
    }
}
