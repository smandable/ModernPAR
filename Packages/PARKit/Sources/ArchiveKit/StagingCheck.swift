import Foundation
import ModernPARCore

/// Looks at items in a staging folder one part at a time, never through a link.
enum StagingCheck {
    /// The file type (`S_IFDIR`, `S_IFREG`, `S_IFLNK`, …) of the item at `relative` under
    /// `root`, read with `lstat` part by part from `root`: nil when the item is missing, or
    /// when `root` or any part on the way is not a real folder (a link included).
    static func mode(of relative: String, under root: String) -> mode_t? {
        var info = stat()
        guard lstat(root, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        var path = root
        let parts = PathText.parts(relative)
        guard !parts.isEmpty else { return S_IFDIR }
        for (position, part) in parts.enumerated() {
            guard part != ".", part != ".." else { return nil }
            path += "/" + part
            guard lstat(path, &info) == 0 else { return nil }
            if position < parts.count - 1, info.st_mode & S_IFMT != S_IFDIR { return nil }
        }
        return info.st_mode & S_IFMT
    }
}
