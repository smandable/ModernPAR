import Foundation

/// Where a PAR2 set's members may live: inside the set's root folder (the folder holding its
/// `.par2` files, which is the engine's base path) and nowhere else.
///
/// The engine opens `<root>/<name>` for every member, where `name` is the Description-packet
/// name after its par2→local translation (`Par2LocalName`). That translation rewrites a
/// leading `/` and every `../`, which is all the engine itself guards. Measured with the
/// vendored engine, these crafted names still reach outside the root or damage what is inside
/// it, so the app refuses such a set before the engine opens it:
///
/// - a path through a symbolic link that leads out of the root (`link/x` with `link` pointing
///   elsewhere): a repair creates the missing file at the link's destination;
/// - a dangling symbolic link at a member's own path: a repair creates the link's target;
/// - a bare `..` or `.` component (`..`, `sub/..`): the engine takes the parent folder (or the
///   root) for a damaged member and tries to rename it aside;
/// - two members that name one file on this volume (`A.bin` and `a.bin` on a case-insensitive
///   volume, or two Unicode spellings of one name), or reach one path through a symbolic link
///   (`b` a link to `a`, `d2/x` with `d2` a link to `d1`): the repair moves the user's file
///   aside as `.1` and then fails, leaving the set worse than it found it — or, when both are
///   missing, writes one member's data over the other's.
///
/// Two hard links to one file are two honest members (a folder deduplicated by `jdupes -L`,
/// `rdfind` or a backup tool): each has its own directory entry, and a repair replaces each
/// entry with a file of its own. They are allowed, and nothing here compares inode numbers,
/// which FAT and exFAT volumes make up.
public enum SetMemberPaths {
    /// Why the engine must not open a set whose members are `names` (as the engine opens them,
    /// already translated) under `root`; nil when every name stays inside it. Reads the disk:
    /// call inside the folder's security scope.
    public static func containmentProblem(names: [String], root: URL) -> String? {
        for name in names {
            if let problem = shapeProblem(name) { return problem }
        }
        if let problem = collisionProblem(names: names, root: root) { return problem }
        let rootReal = realPath(root.path) ?? root.standardizedFileURL.path
        var safeFolders: Set<String> = []
        for name in names {
            if let problem = linkProblem(
                name, root: root, rootReal: rootReal, safeFolders: &safeFolders)
            {
                return problem
            }
        }
        // After the link check, so every path resolved here stays inside the root.
        return identityProblem(names: names, root: root)
    }

    /// The folders holding at least one member, the root first, each at most once: where the
    /// engine's extra-file scan looks for renamed data and for the `name.1` backups an
    /// interrupted repair leaves beside a damaged file. Only folders that exist and stay inside
    /// the root (never through a symbolic link that leads out of it) are returned.
    public static func memberFolders(names: [String], root: URL) -> [URL] {
        let rootReal = realPath(root.path) ?? root.standardizedFileURL.path
        var relatives: Set<String> = []
        for name in names where shapeProblem(name) == nil {
            var parts = name.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count > 1 else { continue }
            parts.removeLast()
            relatives.insert(parts.joined(separator: "/"))
        }
        var folders = [root]
        for relative in relatives.sorted() {
            let path = root.path + "/" + relative
            var info = stat()
            guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
                let real = realPath(path), isInside(real, rootReal, allowingRoot: false)
            else { continue }
            folders.append(root.appendingPathComponent(relative, isDirectory: true))
        }
        return folders
    }

    // MARK: - Checks

    /// An empty name, or a component that is empty, `.` or `..`.
    public static func shapeProblem(_ name: String) -> String? {
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        guard !name.isEmpty, !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
        else {
            return
                "this .par2 is unsafe: it names a file “\(shown(name))”, which is not a plain path inside the set’s folder"
        }
        return nil
    }

    /// Two names that reach one file here: equal after Unicode normalization, and after case
    /// folding unless the volume is case-sensitive (an unknown volume counts as insensitive).
    static func collisionProblem(names: [String], root: URL) -> String? {
        let caseSensitive =
            (try? root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?
            .volumeSupportsCaseSensitiveNames ?? false
        var seen: [String: String] = [:]
        for name in names {
            var key = name.precomposedStringWithCanonicalMapping
            if !caseSensitive {
                key = key.folding(options: [.caseInsensitive], locale: nil)
            }
            if let earlier = seen[key] {
                return
                    "this .par2 is unsafe: it names “\(shown(earlier))” and “\(shown(name))”, which are the same file on this disk"
            }
            seen[key] = name
        }
        return nil
    }

    /// Two names that reach one path once symbolic links are followed: a member that is a
    /// link to another member, or two paths through a linked folder (`d2/x` with `d2` a link
    /// to `d1`, where a repair would write both at `d1/x`). Compared by resolved path, folded
    /// like `collisionProblem`; hard links resolve to their own paths and so stay apart.
    static func identityProblem(names: [String], root: URL) -> String? {
        let caseSensitive =
            (try? root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?
            .volumeSupportsCaseSensitiveNames ?? false
        var seen: [String: String] = [:]
        for name in names {
            guard let key = resolvedKey(name, root: root, caseSensitive: caseSensitive) else {
                continue
            }
            if let earlier = seen[key] {
                return
                    "this .par2 names “\(shown(earlier))” and “\(shown(name))”, which are linked to the same file here (through a symbolic link), so a repair could not restore both"
            }
            seen[key] = name
        }
        return nil
    }

    /// The member's path with every symbolic link resolved: `realpath` of the member when it
    /// exists (a link member resolves to its target), otherwise of its deepest existing folder
    /// plus the rest of the name.
    private static func resolvedKey(_ name: String, root: URL, caseSensitive: Bool) -> String? {
        var parts = name.split(separator: "/").map(String.init)
        var rest: [String] = []
        while true {
            let path = parts.isEmpty ? root.path : root.path + "/" + parts.joined(separator: "/")
            if let real = realPath(path) {
                var key = ([real] + rest).joined(separator: "/")
                    .precomposedStringWithCanonicalMapping
                if !caseSensitive { key = key.folding(options: [.caseInsensitive], locale: nil) }
                return key
            }
            guard !parts.isEmpty else { return nil }
            rest.insert(parts.removeLast(), at: 0)
        }
    }

    /// A symbolic link on the way to (or at) the member's path that leads out of the root, or
    /// a dangling one at the member's own path. Missing components end the walk: the engine
    /// creates them inside the last real folder.
    private static func linkProblem(
        _ name: String, root: URL, rootReal: String, safeFolders: inout Set<String>
    ) -> String? {
        let parts = name.split(separator: "/").map(String.init)
        var relative = ""
        for (index, part) in parts.enumerated() {
            relative = relative.isEmpty ? part : relative + "/" + part
            let isLast = index == parts.count - 1
            if !isLast, safeFolders.contains(relative) { continue }
            let path = root.path + "/" + relative
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            if (info.st_mode & S_IFMT) == S_IFLNK {
                guard let real = realPath(path),
                    isInside(real, rootReal, allowingRoot: !isLast)
                else {
                    return
                        "this .par2 is unsafe: “\(shown(name))” leads through a symbolic link out of the set’s folder"
                }
            }
            if !isLast { safeFolders.insert(relative) }
        }
        return nil
    }

    // MARK: - Helpers

    /// POSIX `realpath` (Foundation keeps the `/var` alias that `realpath` resolves).
    public static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Byte-wise: `path` is `root` itself (when allowed) or below it.
    public static func isInside(_ path: String, _ root: String, allowingRoot: Bool) -> Bool {
        let pathBytes = Array(path.utf8)
        let rootBytes = Array(root.utf8)
        if pathBytes == rootBytes { return allowingRoot }
        let prefix =
            rootBytes.last == UInt8(ascii: "/") ? rootBytes : rootBytes + [UInt8(ascii: "/")]
        return pathBytes.starts(with: prefix)
    }

    /// A name for a message: at most 80 characters.
    private static func shown(_ name: String) -> String {
        name.count > 80 ? String(name.prefix(77)) + "…" : name
    }
}
