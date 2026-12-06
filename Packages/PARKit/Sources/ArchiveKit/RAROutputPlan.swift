import Foundation
import ModernPARCore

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
/// Links. A link entry is always a single item at its own place, never a folder, whatever
/// other flags its header carries, and nothing is ever planned beneath a link's name: an entry
/// whose path leads through a link is withheld. A link is made only when its target, read the
/// way UnRAR reads it for that kind of link, leads one part at a time through planned folders
/// (no link on the way, never above the top, never up to it and back down into the link's
/// own top-level item) to an entry
/// whose full archive name it gives
/// byte for byte — or, for a symlink, to a folder the archive names with that one spelling.
/// Anything else (a target that reaches nothing, another twin, a renamed folder, or outside)
/// is withheld. A symlink whose target the header does not give (RAR 1.5–4.x keeps it in its
/// data) is checked the same way once written, before anything is placed
/// (`symlinkReach(_:writtenTarget:)`).
enum RAROutputPlan {

    struct Plan {
        /// Entry index (archive order) → the staging-relative path it is written to. An entry
        /// missing here has no place and must be withheld.
        var paths: [Int: String] = [:]
        /// Entry index → log lines about the renames that entry is the first to need.
        var notes: [Int: [String]] = [:]
        /// Entry index → why the entry is withheld although its name names a place (a link
        /// whose target reaches no entry of its own, a path through a link). Not in `paths`.
        var withheld: [Int: String] = [:]

        /// What holds each planned output path, by disk key.
        fileprivate var slots: [String: Slot] = [:]
        /// Symlink entry → the folder it is written in, as the archive names it and as
        /// planned.
        fileprivate var symlinkFolders: [Int: Chain] = [:]
        fileprivate var caseSensitive = false

        /// Where a written symlink's text leads, read the way the disk reads it from the
        /// folder the link is in. UnRAR has already turned a Windows link's text into this
        /// form, and refuses one that starts at the top of the disk.
        func symlinkReach(_ index: Int, writtenTarget target: String) -> Reach {
            guard let folder = symlinkFolders[index] else { return .nothing }
            if PathText.hasPrefix(target, "/") { return .outside }
            return walk(target, from: folder)
        }

        fileprivate func key(_ path: some StringProtocol) -> String {
            RAROutputPlan.diskKey(path, caseSensitive: caseSensitive)
        }

        /// Follows `text` one part at a time from `start` through the planned layout.
        fileprivate func walk(_ text: String, from start: Chain) -> Reach {
            var original = start.original
            var output = start.output
            var atTop = false
            let parts = PathText.parts(text).filter { $0 != "." }
            if parts.isEmpty { return folderReach(original, output) }
            for (position, part) in parts.enumerated() {
                let isLast = position == parts.count - 1
                if part == ".." {
                    guard !original.isEmpty else { return .outside }
                    original.removeLast()
                    output.removeLast()
                    if isLast { return folderReach(original, output) }
                    atTop = original.isEmpty
                    continue
                }
                let name = original + [part]
                guard let slot = slots[key((output + [part]).joined(separator: "/"))]
                else { return .nothing }
                if atTop {
                    atTop = false
                    // Back at the top, the target names a top-level item by its archive name.
                    // Coming down into the link's own item, that name may not be the one the
                    // item is placed under: an output that is that one item goes into the
                    // destination as it is, as "d 2" beside the user's own `d`, say. Another
                    // top-level item is fine: both are then in the output, which is placed
                    // as one folder holding them, so they keep their names.
                    if case .folder(let path, _) = slot, let own = start.output.first,
                        key(path) == key(own)
                    {
                        return .throughTop
                    }
                }
                switch slot {
                case .entry(let index, let entryName, let isLink):
                    if isLink { return .throughLink }
                    // A file on the way leads nowhere.
                    guard isLast else { return .nothing }
                    return entryName == Array(name.joined(separator: "/").utf8)
                        ? .entry(index) : .anotherName
                case .folder(let path, _):
                    original = name
                    output = PathText.parts(path)
                    if isLast { return folderReach(original, output) }
                }
            }
            return .nothing
        }

        /// A walk that ends on a folder: the top is not an entry of the archive's; any other
        /// folder counts only when the archive names it with exactly this one spelling.
        private func folderReach(_ original: [String], _ output: [String]) -> Reach {
            guard !original.isEmpty else { return .outside }
            let path = output.joined(separator: "/")
            guard case .folder(_, let spellings) = slots[key(path)],
                spellings == [Array(original.joined(separator: "/").utf8)]
            else { return .anotherName }
            return .folder(path)
        }
    }

    /// Where a link's target leads in the planned layout.
    enum Reach: Equatable {
        /// The entry at this index: the archive's own name for it, byte for byte.
        case entry(Int)
        /// The planned folder at this staging-relative path, named with that one spelling.
        case folder(String)
        /// No planned item there.
        case nothing
        /// A link on the way.
        case throughLink
        /// Above the top, or the top itself, or the top of the disk.
        case outside
        /// Up to the top and down again into the link's own top-level item, whose archive
        /// name the placed output may not keep.
        case throughTop
        /// An item that holds another name there (a twin, a renamed folder, a folder named
        /// in more than one spelling).
        case anotherName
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
            /// A Unix symlink: the disk resolves the text later, from where the link is.
            case symlink
            /// A Windows symlink or junction: UnRAR drops a leading `\??\` and turns `\` into
            /// `/`, then writes a symlink.
            case windowsSymlink
            /// UnRAR looks up the archive name it gives (`\` read as `/`) and links to it.
            case hardLink
            /// The same lookup; the file is copied.
            case fileCopy
        }

        var kind: Kind
        /// nil when the header does not say (a RAR 1.5–4.x symlink keeps it in its data, and
        /// a target that cannot be read whole is not passed on).
        var target: String?
        /// The header gives a target, but not one that can be passed on whole (too long, or
        /// a NUL or bytes that are not UTF-8 inside it): UnRAR may read it further than any
        /// name the plan could check, so the link is never made.
        var targetCut = false

        /// From the shim's UNRARSHIM_REDIRECT_* kind; nil for a plain entry.
        init?(kind: Int32, target: String?, targetCut: Bool = false) {
            switch kind {
            case 1: self.kind = .symlink
            case 2, 3: self.kind = .windowsSymlink
            case 4: self.kind = .hardLink
            case 5: self.kind = .fileCopy
            default: return nil
            }
            self.target = target
            self.targetCut = targetCut
        }

        init(_ kind: Kind, target: String?) {
            self.kind = kind
            self.target = target
        }

        var isSymlink: Bool { kind == .symlink || kind == .windowsSymlink }
    }

    /// What holds an output path: a folder (with every spelling the archive gives it, byte for
    /// byte), or one entry (by its full archive name, byte for byte).
    fileprivate enum Slot {
        case folder(path: String, spellings: Set<[UInt8]>)
        case entry(index: Int, name: [UInt8], isLink: Bool)
    }

    /// A folder as the archive names it, part by part, and where it is planned.
    fileprivate struct Chain {
        var original: [String]
        var output: [String]
    }

    static let throughLinkReason = "its path leads through a link"

    /// `rules`: how the destination's disk compares names (`DiskNameRules`); the Unicode form
    /// never tells two names apart on a Mac disk.
    static func plan(_ entries: [Entry], rules: DiskNameRules = .caseBlind) -> Plan {
        let caseSensitive = rules.caseSensitive
        func note(_ original: String, _ renamed: String) -> String {
            Self.note(original, renamed, caseSensitive: caseSensitive)
        }
        var plan = Plan(caseSensitive: caseSensitive)
        func key(_ path: some StringProtocol) -> String { plan.key(path) }
        // A folder as the archive names it (disk key) → where it really goes.
        var folders: [String: String] = [:]
        // A name as written on this disk.
        func written(_ part: String) -> String {
            rules.windowsSafeNames ? DiskNameRules.windowsSafe(part) : part
        }
        // Names the archive itself uses: no renamed entry takes one.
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
                let key = key(candidate)
                if plan.slots[key] == nil, !reserved.contains(key) { return candidate }
                number += 1
            }
        }

        // The output path of the folder the archive calls `components`, renaming it (once)
        // when a file already has its name; nil when a link has a name on the way, since
        // nothing is ever planned beneath a link. `index` carries the note for that rename.
        func folder(_ components: ArraySlice<String>, index: Int) -> String? {
            var original = ""
            var output = ""
            for part in components {
                original = join(original, part)
                let spelling = Array(original.utf8)
                if let mapped = folders[key(original)] {
                    if case .folder(let path, var spellings) = plan.slots[key(mapped)] {
                        spellings.insert(spelling)
                        plan.slots[key(mapped)] = .folder(path: path, spellings: spellings)
                    }
                    output = mapped
                    continue
                }
                let name = written(part)
                var candidate = join(output, name)
                if name != part,
                    reserved.contains(key(candidate)) || plan.slots[key(candidate)] != nil
                {
                    // A name made writable never takes one the archive uses.
                    candidate = freeSibling(of: candidate)
                }
                switch plan.slots[key(candidate)] {
                case .entry(_, _, let isLink)?:
                    if isLink { return nil }
                    let renamed = freeSibling(of: candidate)
                    plan.notes[index, default: []].append(note(original, renamed))
                    candidate = renamed
                    plan.slots[key(candidate)] = .folder(path: candidate, spellings: [spelling])
                case .folder(let path, var spellings)?:
                    spellings.insert(spelling)
                    plan.slots[key(candidate)] = .folder(path: path, spellings: spellings)
                    candidate = path
                case nil:
                    if name != part {
                        plan.notes[index, default: []].append(
                            Self.notAllowedNote(original, candidate))
                    }
                    plan.slots[key(candidate)] = .folder(path: candidate, spellings: [spelling])
                }
                folders[key(original)] = candidate
                output = candidate
            }
            return output
        }

        for (index, entry) in entries.enumerated() {
            // Read the way the disk reads it; a path that still climbs out has no place.
            guard let path = entry.path else { continue }
            let components = PathText.parts(path).filter { $0 != "." }
            guard let last = components.last, !components.contains("..") else { continue }
            // A link is one item at its own place, whatever its directory flag says.
            if entry.isDirectory && entry.link == nil {
                guard let output = folder(components[...], index: index) else {
                    plan.withheld[index] = throughLinkReason
                    continue
                }
                plan.paths[index] = output
                continue
            }
            guard let parent = folder(components.dropLast(), index: index) else {
                plan.withheld[index] = throughLinkReason
                continue
            }
            let name = written(last)
            var candidate = join(parent, name)
            if name != last {
                if plan.slots[key(candidate)] != nil || reserved.contains(key(candidate)) {
                    candidate = freeSibling(of: candidate)
                }
                plan.notes[index, default: []].append(Self.notAllowedNote(path, candidate))
            } else if plan.slots[key(candidate)] != nil {
                let renamed = freeSibling(of: candidate)
                plan.notes[index, default: []].append(note(path, renamed))
                candidate = renamed
            }
            plan.slots[key(candidate)] = .entry(
                index: index, name: Array(components.joined(separator: "/").utf8),
                isLink: entry.link != nil)
            plan.paths[index] = candidate
        }

        // Every slot is known now (a symlink may name a later entry), and a link withheld
        // below keeps its slot, so nothing reaches through its name either.
        for (index, entry) in entries.enumerated() {
            guard let link = entry.link, let output = plan.paths[index], let path = entry.path
            else { continue }
            let folder = Chain(
                original: Array(PathText.parts(path).filter { $0 != "." }.dropLast()),
                output: Array(PathText.parts(output).dropLast()))
            let problem: String?
            switch link.kind {
            case .hardLink, .fileCopy:
                if entry.isDirectory {
                    // UnRAR would make a folder of it.
                    problem = "a file copy marked as a folder"
                } else if let target = link.target {
                    // UnRAR reads `\` as `/` first, then the name the way it reads an entry's.
                    let reach =
                        enginePath(for: PathText.slashed(target))
                        .map { plan.walk($0, from: Chain(original: [], output: [])) } ?? .outside
                    if case .entry(let target) = reach {
                        // It must already be written when the link is made.
                        problem =
                            target < index
                            ? nil : "a link to an entry that comes after it in the archive"
                    } else {
                        problem = reason(reach)
                    }
                } else {
                    problem = "a link whose target cannot be read whole"
                }
            case .symlink, .windowsSymlink:
                plan.symlinkFolders[index] = folder
                guard var target = link.target else {
                    // A RAR 1.5–4.x target is checked once written.
                    problem = link.targetCut ? "a link whose target cannot be read whole" : nil
                    break
                }
                if link.kind == .windowsSymlink {
                    if let rest = PathText.removingPrefix("\\??\\", from: target)
                        ?? PathText.removingPrefix("/??/", from: target)
                    {
                        target = rest
                    }
                    target = PathText.slashed(target)
                }
                switch plan.symlinkReach(index, writtenTarget: target) {
                case .entry, .folder: problem = nil
                case let other: problem = reason(other)
                }
            }
            if let problem {
                plan.paths[index] = nil
                plan.withheld[index] = problem
            }
        }
        return plan
    }

    /// The log's reason for a link whose target does not reach an entry of its own.
    static func reason(_ reach: Reach) -> String {
        switch reach {
        case .entry, .folder, .anotherName:
            return "a link whose target shares its name with another entry on this disk"
        case .nothing: return "a link whose target is not an entry of this archive"
        case .throughLink: return "a link whose target leads through another link"
        case .outside: return "a link whose target is outside the destination"
        case .throughTop: return "a link whose target leads through the top of the output"
        }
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
        let parts = PathText.parts(String(String.UnicodeScalarView(s[start...])))
            .filter { $0 != "." }
        guard !parts.isEmpty, !parts.contains("..") else { return nil }
        return parts.joined(separator: "/")
    }

    /// How the disk compares two relative paths: Swift's `String` equality and hashing already
    /// ignore the Unicode form, as every Mac disk does; letter case counts only on a
    /// case-sensitive one. Mac OS Extended also passes over some invisible formatting
    /// characters (`ignoredByMacOSExtended`), so they are left out of every key: two names
    /// that differ only by them are one name (on APFS that renames a twin it did not have
    /// to, the safe side).
    fileprivate static func diskKey(_ path: some StringProtocol, caseSensitive: Bool) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in path.unicodeScalars where !ignoredByMacOSExtended(scalar) {
            scalars.append(scalar)
        }
        let visible = String(scalars)
        return caseSensitive ? visible : visible.folding(options: .caseInsensitive, locale: nil)
    }

    /// Characters a case-insensitive Mac OS Extended disk skips when it compares names: zero
    /// width spaces and joiners, direction marks and embeddings, the deprecated format
    /// characters, and the byte order mark.
    static func ignoredByMacOSExtended(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x200B...0x200F, 0x202A...0x202E, 0x206A...0x206F, 0xFEFF: return true
        default: return false
        }
    }

    /// Every path an entry uses, its parent folders included.
    private static func namesInArchive(_ paths: [String], caseSensitive: Bool) -> Set<String> {
        var names = Set<String>()
        for path in paths {
            var prefix = ""
            for part in PathText.parts(path) where part != "." {
                prefix = prefix.isEmpty ? String(part) : prefix + "/" + part
                names.insert(diskKey(prefix, caseSensitive: caseSensitive))
            }
        }
        return names
    }

    private static func notAllowedNote(_ original: String, _ renamed: String) -> String {
        "Saved \"\(original)\" as \"\((renamed as NSString).lastPathComponent)\": that name is not allowed on this disk."
    }

    private static func note(_ original: String, _ renamed: String, caseSensitive: Bool) -> String {
        "Saved \"\(original)\" as \"\((renamed as NSString).lastPathComponent)\": an earlier entry already uses that name here (names that differ only in \(caseSensitive ? "Unicode form" : "letter case or Unicode form") are the same name on this disk)."
    }
}
