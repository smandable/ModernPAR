import Foundation

/// One post-processing rule: after a set verifies/repairs successfully, the first rule (top to
/// bottom) whose filename pattern matches a file in the set fires — exactly one per set.
/// (doc-01 §4 "Post-processing rules"; ROADMAP Phase 5, editor in Phase 7)
public struct PostProcessRule: Sendable, Equatable, Codable, Identifiable {
    /// The original's action types (doc-01 §4.2) minus the Terminal/AppleScript action,
    /// which is deliberately dropped for v1; plus the two built-in extractors, which user
    /// rules may also target (e.g. `*.cbr` → built-in Unrar).
    public enum Action: Sendable, Equatable, Codable {
        case builtInUnrar
        case builtInUnzip
        /// The built-in 7z extractor (system libarchive; v1.3).
        case builtIn7z
        /// Open the matched file as if double-clicked in Finder (`PostProcess1`).
        case openInFinder
        /// Open the matched file with a chosen application (`PostProcess2`/`3`).
        case openWithApp(appPath: String, appName: String)
    }

    public var id: UUID
    public var name: String
    /// Case-insensitive filename glob (`*`, `?`, `[…]`), matched against each file name.
    public var pattern: String
    public var action: Action

    public init(id: UUID = UUID(), name: String, pattern: String, action: Action) {
        self.id = id
        self.name = name
        self.pattern = pattern
        self.action = action
    }

    public func matches(_ filename: String) -> Bool {
        // FNM_PATHNAME so `*` never spans a `/` — a roster name like "../x.zip" cannot match
        // "*.zip" and drive extraction outside the set's folder. (Phase 5 review)
        fnmatch(pattern, filename, FNM_CASEFOLD | FNM_PATHNAME) == 0
    }
}

/// The ordered rule list the editor manages. Matching the original (doc-01 §4.2): the
/// built-in Unrar rule is ALWAYS LAST and cannot be edited, deleted, or moved — it is not
/// stored in `rules` at all, which makes the invariant structural. (This reconciles Phase 5's
/// deliberate rar-first divergence: a set carrying both a `.zip` and a `.rar` now consumes
/// the zip, as the original did.)
public struct PostProcessRules: Sendable, Equatable, Codable {
    /// The user-editable, reorderable rules. The pinned built-in Unrar rule is appended at
    /// match time, never persisted.
    public var rules: [PostProcessRule]

    public init(rules: [PostProcessRule]) {
        self.rules = rules
    }

    /// Stable ids so the standard rules and the pinned rule keep their editor selection and
    /// equality across launches (a random UUID would differ per process).
    public static let builtInUnrarID = UUID(uuidString: "B0117177-0000-4000-8000-0000004E5241")!
    static let standardUnzipID = UUID(uuidString: "B0117177-0000-4000-8000-0000005A4950")!
    static let standard7zID = UUID(uuidString: "B0117177-0000-4000-8000-000000377A00")!
    static let standard7zSplitID = UUID(uuidString: "B0117177-0000-4000-8000-000000377A01")!

    /// The original's non-editable "Built-in Unrar" rule, always evaluated last.
    public static let builtInUnrarRule = PostProcessRule(
        id: builtInUnrarID, name: "Built-in Unrar", pattern: "*.rar", action: .builtInUnrar)

    /// Every rule in match order: user rules first, the pinned built-in Unrar rule last.
    public var allRules: [PostProcessRule] { rules + [Self.builtInUnrarRule] }

    /// The standard 7z rules (v1.3): single `.7z` files, and the first volume of a 7-Zip
    /// split (`name.7z.001`) — one glob cannot match both without also matching unrelated
    /// names. The extractor finds a split's other volumes itself.
    static let standard7zRules = [
        PostProcessRule(
            id: standard7zID, name: "Built-in 7-Zip", pattern: "*.7z", action: .builtIn7z),
        PostProcessRule(
            id: standard7zSplitID, name: "Built-in 7-Zip (split)", pattern: "*.7z.001",
            action: .builtIn7z),
    ]

    /// The default rule set: `.zip` → built-in Unzip and `.7z` → built-in 7-Zip (both the
    /// system libarchive) as the user rules, then the pinned Unrar rule. StuffIt is dropped
    /// (dead tech, doc-01 §4.1).
    public static let standard = PostProcessRules(
        rules: [
            PostProcessRule(
                id: standardUnzipID, name: "Built-in Unzip", pattern: "*.zip",
                action: .builtInUnzip)
        ] + standard7zRules)

    /// A rule list saved before the 7z rules existed, with them added once — after every
    /// existing user rule, so a rule the user wrote for 7z files before ModernPAR handled them
    /// (`*.7z` → an app, `*.001`, `*.7z.001`) still matches first and keeps firing. A standard
    /// rule that an existing rule already claims for its own kind of name is not added at
    /// all: it could never fire. Rules already present (by id) are not added twice.
    public func addingStandard7zRules() -> PostProcessRules {
        let missing = Self.standard7zRules.filter { standard in
            guard !rules.contains(where: { $0.id == standard.id }) else { return false }
            let claimed = Self.sampleName(for: standard)
            return !rules.contains { $0.matches(claimed) }
        }
        guard !missing.isEmpty else { return self }
        return PostProcessRules(rules: rules + missing)
    }

    /// A file name only `rule` (one of the standard 7z rules) is there to match.
    private static func sampleName(for rule: PostProcessRule) -> String {
        rule.id == standard7zSplitID ? "archive.7z.001" : "archive.7z"
    }

    /// Top-to-bottom over `allRules`, first match wins, ONE rule fires per set. Within a
    /// rule, the first matching filename (roster order) is the payload — for multi-volume
    /// sets the extractor normalizes any volume to the set's first volume itself.
    public func firstMatch(in filenames: [String]) -> (rule: PostProcessRule, filename: String)? {
        for rule in allRules {
            if let filename = filenames.first(where: rule.matches) {
                return (rule, filename)
            }
        }
        return nil
    }

    /// `firstMatch(in:)` over a set's rows: patterns match the FILE NAME the list shows (the
    /// last component of a member in a subfolder, so `*.rar` finds `CD1/movie.rar`), and the
    /// matched row comes back so the caller can hand over the file on disk (`nameOnDisk`) —
    /// the one the engine verified, which a crafted Unicode name can differ from.
    ///
    /// An Open action hands that file to Finder or an app, which go by the file's own name, so
    /// an Open rule must match the on-disk name as well as the listed one: a row listed as
    /// `notes.txt` whose file is `notes.pdf` is not opened by a `*.txt` rule. An extractor
    /// reads the file as its own format whatever it is called, so for it the listed name is
    /// enough.
    public func firstMatch(inRows rows: [FileEntry]) -> (rule: PostProcessRule, file: FileEntry)? {
        for rule in allRules {
            if let file = rows.first(where: { Self.rule(rule, matches: $0) }) {
                return (rule, file)
            }
        }
        return nil
    }

    private static func rule(_ rule: PostProcessRule, matches file: FileEntry) -> Bool {
        func fileName(_ path: String) -> String { PathText.lastPart(path) }
        guard rule.matches(fileName(file.name)) else { return false }
        switch rule.action {
        case .builtInUnrar, .builtInUnzip, .builtIn7z:
            return true
        case .openInFinder, .openWithApp:
            return file.diskName == nil || rule.matches(fileName(file.nameOnDisk))
        }
    }

    /// The path (inside the set's folder) of the file a post-process action may be handed for
    /// `file`: its on-disk name, which may lead into subfolders of the set's folder. The roster
    /// is untrusted, so anything but plain, non-hidden components is refused (nil) — no empty,
    /// `.` or `..` component, and none of the engine's own escape markers (`%2E%2E` for a `..`
    /// it defused, a leading `%2F` for an absolute path): a hostile set must not point an
    /// action at a sibling or parent folder. The caller still resolves the path with
    /// `SetMemberLocation`, which refuses a symbolic link out of the folder.
    public static func payloadName(for file: FileEntry) -> String? {
        let name = file.nameOnDisk
        let parts = PathText.parts(name, omittingEmpty: false)
        guard !name.isEmpty, !parts.isEmpty,
            !parts.contains(where: {
                $0.isEmpty || PathText.hasPrefix($0, ".") || $0 == "%2E%2E"
            }),
            !PathText.hasPrefix(name, "%2F")
        else { return nil }
        return name
    }

    // MARK: - Editor operations (ROADMAP Phase 7 "New/Modify/Delete/Up/Down/Standard"; drag)

    /// The pinned rule rejects every edit; these are no-ops for it and out-of-range ids.
    public func canEdit(_ id: UUID) -> Bool {
        rules.contains { $0.id == id }
    }

    public mutating func delete(_ id: UUID) {
        rules.removeAll { $0.id == id }
    }

    public mutating func moveUp(_ id: UUID) {
        guard let index = rules.firstIndex(where: { $0.id == id }), index > 0 else { return }
        rules.swapAt(index, index - 1)
    }

    public mutating func moveDown(_ id: UUID) {
        guard let index = rules.firstIndex(where: { $0.id == id }), index < rules.count - 1
        else { return }
        rules.swapAt(index, index + 1)
    }

    /// A drag in the editor's list, in the list's own positions (the pinned rule shown last).
    /// The pinned rule never moves, and nothing lands below it.
    public mutating func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        let moving = source.filter { $0 < rules.count }.sorted()
        guard !moving.isEmpty else { return }
        let target = min(max(destination, 0), rules.count)
        let moved = moving.map { rules[$0] }
        var rest = rules
        for index in moving.reversed() { rest.remove(at: index) }
        let landing = target - moving.filter { $0 < target }.count
        rest.insert(contentsOf: moved, at: landing)
        rules = rest
    }

    public mutating func upsert(_ rule: PostProcessRule) {
        if let index = rules.firstIndex(where: { $0.id == rule.id }) {
            rules[index] = rule
        } else {
            rules.append(rule)
        }
    }
}
