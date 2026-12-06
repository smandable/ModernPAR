import Foundation

/// Where every RAR entry lands in staging, decided before anything is written. UnRAR replaces
/// whatever stands at an entry's path (the DLL build answers its own "replace?" question with
/// yes), and a Mac disk treats names that differ only in letter case or Unicode form as one
/// name — so `Makefile` / `makefile`, or the two Unicode forms of `café.txt`, would silently
/// land on each other, and a folder entry landing on an extracted file would delete it.
///
/// The plan gives the same result as the zip and 7z engine, decided up front instead of by
/// looking at the disk: an earlier entry always keeps its place; a later file whose name is
/// taken is saved as "name 2" (the first number no entry of the archive uses, so a real entry
/// never loses its own name to a renamed twin); a folder whose name a file already has is
/// renamed the same way and takes everything in it along. UnRAR hands the names over byte for
/// byte, so both Unicode forms arrive and both can be kept.
///
/// Every entry is written through the shim's per-entry redirect (`destination_override`) to
/// the place planned for it, so UnRAR never picks a path of its own: an entry the plan has no
/// place for is withheld and counted as not delivered, never left to land where it likes.
///
/// A link reaches its target by name, which UnRAR (a hard link or file copy) or the disk (a
/// symlink) looks up the same case- and form-blind way: once a twin is renamed, that name can
/// reach the other twin. A link is made only when its target name reaches exactly the entry
/// the archive names, or nothing of the archive's at all; otherwise it is withheld.
enum RAROutputPlan {

    struct Plan {
        /// Entry index (archive order) → the staging-relative path it is written to. An entry
        /// missing here has no place and must be withheld.
        var paths: [Int: String] = [:]
        /// Entry index → log lines about the renames that entry is the first to need.
        var notes: [Int: [String]] = [:]
        /// Entry index → why the entry is withheld although it has a place (a link whose
        /// target would reach another entry). These are not in `paths`.
        var withheld: [Int: String] = [:]
    }

    struct Entry {
        /// The staging-relative path the entry names; nil when it names no place inside the
        /// destination (it is then withheld).
        var path: String?
        var isDirectory: Bool
        var link: Link? = nil
    }

    /// A link entry's kind and what it names.
    struct Link {
        enum Kind {
            /// The disk resolves the text later, from where the link is.
            case symlink
            /// A hard link or file copy: UnRAR looks up the archive name it gives.
            case reference
        }

        var kind: Kind
        /// nil when the header does not say (a RAR 1.5–4.x symlink keeps it in its data).
        var target: String?

        /// From the shim's UNRARSHIM_REDIRECT_* kind; nil for a plain entry.
        init?(kind: Int32, target: String?) {
            switch kind {
            case 1, 2, 3: self.kind = .symlink
            case 4, 5: self.kind = .reference
            default: return nil
            }
            self.target = target
        }

        init(_ kind: Kind, target: String?) {
            self.kind = kind
            self.target = target
        }
    }

    /// What holds an output path: a folder, or a file by the last part of the name the
    /// archive gave it.
    private enum Kind: Equatable {
        case folder
        case file(String)
    }

    /// `caseSensitive`: the destination's disk tells names that differ only in letter case
    /// apart (a case-sensitive volume); the Unicode form never tells two names apart on a Mac
    /// disk. When that cannot be read, the plan takes the disk to be case-blind, which at
    /// worst renames a twin it did not have to.
    static func plan(_ entries: [Entry], caseSensitive: Bool = false) -> Plan {
        func diskKey(_ path: some StringProtocol) -> String {
            Self.diskKey(path, caseSensitive: caseSensitive)
        }
        func note(_ original: String, _ renamed: String) -> String {
            Self.note(original, renamed, caseSensitive: caseSensitive)
        }
        var plan = Plan()
        // Output paths already used, by disk key.
        var kinds: [String: Kind] = [:]
        // A folder as the archive names it (disk key) → where it really goes.
        var folders: [String: String] = [:]
        let reserved = namesInArchive(entries.compactMap(\.path), caseSensitive: caseSensitive)

        func join(_ parent: String, _ name: some StringProtocol) -> String {
            parent.isEmpty ? String(name) : parent + "/" + name
        }

        func freeSibling(of path: String) -> String {
            let parent = (path as NSString).deletingLastPathComponent
            let name = (path as NSString).lastPathComponent as NSString
            let ext = name.pathExtension
            let stem = name.deletingPathExtension
            var number = 2
            while true {
                let candidate = join(
                    parent, ext.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(ext)")
                let key = diskKey(candidate)
                if kinds[key] == nil, !reserved.contains(key) { return candidate }
                number += 1
            }
        }

        // The output path of the folder the archive calls `components`, renaming it (once)
        // when a file already has its name. `index` carries the note for that rename.
        func folder(_ components: ArraySlice<Substring>, index: Int) -> String {
            var original = ""
            var output = ""
            for part in components {
                original = join(original, part)
                if let mapped = folders[diskKey(original)] {
                    output = mapped
                    continue
                }
                var candidate = join(output, part)
                if case .file = kinds[diskKey(candidate)] {
                    let renamed = freeSibling(of: candidate)
                    plan.notes[index, default: []].append(note(original, renamed))
                    candidate = renamed
                }
                kinds[diskKey(candidate)] = .folder
                folders[diskKey(original)] = candidate
                output = candidate
            }
            return output
        }

        for (index, entry) in entries.enumerated() {
            // Read the way the disk reads it; a path that still climbs out has no place.
            guard let path = entry.path else { continue }
            let components = path.split(separator: "/").filter { $0 != "." }
            guard let last = components.last, !components.contains("..") else { continue }
            let output: String
            if entry.isDirectory {
                output = folder(components[...], index: index)
            } else {
                var candidate = join(folder(components.dropLast(), index: index), last)
                if kinds[diskKey(candidate)] != nil {
                    let renamed = freeSibling(of: candidate)
                    plan.notes[index, default: []].append(note(path, renamed))
                    candidate = renamed
                }
                kinds[diskKey(candidate)] = .file(String(last))
                output = candidate
            }
            plan.paths[index] = output
        }

        // Follows a name the way the disk looks it up, one part at a time, from a folder given
        // both as the archive names it and as where it really went (`..` climbs back up). True
        // when the name reaches the entry it names, or nothing of the archive's (a part that
        // is missing or a file on the way leaves nothing to reach); false when it would reach
        // a twin, or a folder that was renamed away from that name. Climbing above the top is
        // left to UnRAR, which refuses such a link.
        func reachesItsOwn(
            _ parts: [Substring], from start: (original: [String], output: [String])
        ) -> Bool {
            var original = start.original
            var output = start.output
            let named = parts.filter { $0 != "." && !$0.isEmpty }
            for (position, part) in named.enumerated() {
                if part == ".." {
                    guard !original.isEmpty else { return true }
                    original.removeLast()
                    output.removeLast()
                    continue
                }
                let originalPath = join(original.joined(separator: "/"), part)
                let looked = join(output.joined(separator: "/"), part)
                let held = kinds[diskKey(looked)]
                let folder = folders[diskKey(originalPath)]
                let isLast = !named[(position + 1)...].contains { $0 != ".." }
                if !isLast {
                    // A folder on the way. One the archive does not have reaches nothing of
                    // its own, unless a renamed folder sits at that name.
                    guard let folder else { return held != .folder }
                    guard diskKey(folder) == diskKey(looked) else { return false }
                    original.append(String(part))
                    output.append(String((folder as NSString).lastPathComponent))
                    continue
                }
                switch held {
                case nil:
                    return true
                case .folder:
                    return folder.map { diskKey($0) == diskKey(looked) } ?? false
                case .file(let name):
                    // Byte for byte: the other Unicode form is the twin.
                    return name.utf8.elementsEqual(part.utf8)
                }
            }
            return true
        }

        let renamedAny = !plan.notes.isEmpty
        for (index, entry) in entries.enumerated() {
            guard let link = entry.link, let output = plan.paths[index], let path = entry.path
            else { continue }
            let reaches: Bool
            switch (link.kind, link.target) {
            case (.reference, let target?):
                // UnRAR reads the name from the top, the way it reads an entry's own.
                reaches =
                    enginePath(for: target).map {
                        reachesItsOwn($0.split(separator: "/"), from: ([], []))
                    } ?? false
            case (.symlink, let target?):
                // The disk reads it from the folder the link is really in; a target that
                // starts at the top of the disk is outside the destination.
                let folder = (
                    original: path.split(separator: "/").filter { $0 != "." }.dropLast()
                        .map(String.init),
                    output: output.split(separator: "/").dropLast().map(String.init)
                )
                reaches =
                    target.hasPrefix("/") || target.hasPrefix("\\")
                    || reachesItsOwn(target.split(separator: "/"), from: folder)
            case (_, nil):
                // Unknown target: only a renamed entry could be reached wrongly.
                reaches = !renamedAny
            }
            if !reaches {
                plan.paths[index] = nil
                plan.withheld[index] =
                    link.target == nil
                    ? "a link whose target may be an entry saved under another name"
                    : "a link whose target shares its name with another entry on this disk"
            }
        }
        return plan
    }

    /// The staging-relative path an entry name stands for: UnRAR's `ConvertPath` (pathfn.cpp)
    /// as built for the Mac, where only `/` divides a path and there are no drive letters,
    /// then read the way the disk reads it. Only what follows the last `/../` is kept, then
    /// any leading `//server/share/`, `./`, `../` and slashes go; of what is left, empty and
    /// `.` parts name nothing (`a/./b` and `a//b` are `a/b` on disk). nil when no part is
    /// left, or when a `..` part still is (a bare `..`): the entry names no place inside the
    /// destination.
    static func enginePath(for name: String) -> String? {
        let s = Array(name.unicodeScalars)
        func at(_ i: Int) -> Unicode.Scalar? { i < s.count ? s[i] : nil }
        var start = 0
        for i in s.indices where s[i] == "/" && at(i + 1) == "." && at(i + 2) == "." {
            if at(i + 3) == nil {
                start = i + 3
            } else if at(i + 3) == "/" {
                start = i + 4
            }
        }
        while start < s.count {
            var i = start
            if s[i] == "/", at(i + 1) == "/" {
                var slashes = 0
                for j in (i + 2)..<s.count where s[j] == "/" {
                    slashes += 1
                    if slashes == 2 {
                        i = j + 1
                        break
                    }
                }
            }
            var j = i
            while j < s.count {
                if s[j] == "/" {
                    i = j + 1
                } else if s[j] != "." {
                    break
                }
                j += 1
            }
            if i == start { break }
            start = i
        }
        guard start < s.count else { return nil }
        let parts = String(String.UnicodeScalarView(s[start...]))
            .split(separator: "/").filter { $0 != "." }
        guard !parts.isEmpty, !parts.contains("..") else { return nil }
        return parts.joined(separator: "/")
    }

    /// How the disk compares two relative paths: Swift's `String` equality and hashing already
    /// ignore the Unicode form, as every Mac disk does; letter case counts only on a
    /// case-sensitive one.
    private static func diskKey(_ path: some StringProtocol, caseSensitive: Bool) -> String {
        caseSensitive ? String(path) : path.folding(options: .caseInsensitive, locale: nil)
    }

    /// Every path an entry uses, its parent folders included.
    private static func namesInArchive(_ paths: [String], caseSensitive: Bool) -> Set<String> {
        var names = Set<String>()
        for path in paths {
            var prefix = ""
            for part in path.split(separator: "/") where part != "." {
                prefix = prefix.isEmpty ? String(part) : prefix + "/" + part
                names.insert(diskKey(prefix, caseSensitive: caseSensitive))
            }
        }
        return names
    }

    private static func note(_ original: String, _ renamed: String, caseSensitive: Bool) -> String {
        "Saved \"\(original)\" as \"\((renamed as NSString).lastPathComponent)\": an earlier entry already uses that name here (names that differ only in \(caseSensitive ? "Unicode form" : "letter case or Unicode form") are the same name on this disk)."
    }
}
