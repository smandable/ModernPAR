import Foundation
import ModernPARCore
import Par2Cxx

/// Scaffolding shared by `EmbeddedEngine` and `HelperProcessEngine`: both drive the same
/// par2cmdline-turbo code (in-process vs. subprocess), so scope handling, roster painting,
/// extra-file gathering, result mapping, and run serialization are identical by design —
/// the protocol-level test suite holds them to it.
enum EngineRunSupport {
    /// ALL engine runs serialize here: a cancelled run keeps its engine (and its files) briefly
    /// while unwinding, and a follow-up run must never overlap it on the same files.
    static let serialQueue = DispatchQueue(label: "org.modernpar.par2-engine", qos: .userInitiated)

    struct Scopes {
        let anchor: URL?
        let stops: [URL]
        func end() {
            for url in stops { url.stopAccessingSecurityScopedResource() }
        }
    }

    /// Resolves the route's bookmarks (folder first — repair writes into it) and returns the
    /// anchor `.par2` URL. The caller must `end()` the scopes when the run finishes.
    static func beginScopes(for route: SessionRoute) -> Scopes {
        var stops: [URL] = []
        if let data = route.folderBookmark, let folder = try? ScopedAccess.resolve(data),
            folder.didStart
        {
            stops.append(folder.url)
        }
        var anchor: URL?
        if let data = route.anchorBookmark, let resolved = try? ScopedAccess.resolve(data) {
            anchor = resolved.url
            if resolved.didStart { stops.append(resolved.url) }
        }
        return Scopes(anchor: anchor, stops: stops)
    }

    /// What the output parser needs from the native parse: engine-printed name → row id, each
    /// recovery-set file's source-block count (row id → `ceil(size / sliceSize)`, the engine's
    /// own per-file allocation) for the "Blocks needed" column, and the row ids of the
    /// NON-recovery ("other") files — listed in the Main packet but not part of the recovery
    /// set. The parser keeps those rows "not in set" (never a dangling "checking"/"missing") and
    /// reports `.onlyNonRecoverableMissing` rather than `.allFilesOK` when one is absent or
    /// unreadable.
    struct Roster {
        var fileIDsByName: [String: UUID] = [:]
        var blockCounts: [UUID: Int] = [:]
        /// Per recovery-set file, its slices whose content occurs more than once in the set.
        var duplicateBlockCounts: [UUID: Int] = [:]
        var nonRecoveryIDs: Set<UUID> = []
        /// The names the engine will open as target files, for `extraFiles(near:targetNames:)`.
        var targetNames: [String] = []
        /// Set when the set is malformed in a way the in-process engine cannot survive; the
        /// caller must fail the run instead of starting the engine (see `rejectionReason`).
        var rejection: String? = nil
        /// The set as read for this run carries the empty-file checksum defect: it may be
        /// verified, never repaired (see `stopsForDefect(repairing:roster:continuation:)`).
        var emptyFileDefect: Par2EmptyFileDefect? = nil
    }

    /// Whether this run ends before the engine starts: a repair is never run against a set
    /// with the empty-file checksum defect, whatever the route asked for. The session checks
    /// the set it read when the window opened; this is the set the engine is about to read,
    /// and every caller goes through it. A repair route then ends as a set found defective
    /// at open does (`.unreliableChecksums`); a verify still runs, and only reports the defect.
    static func stopsForDefect(
        repairing requested: Bool, roster: Roster,
        continuation: AsyncStream<EngineEvent>.Continuation
    ) -> Bool {
        guard let defect = roster.emptyFileDefect else { return false }
        continuation.yield(.emptyFileDefectFound(defect))
        guard requested else { return false }
        continuation.yield(.logLine(defect.explanation))
        continuation.yield(.logLine(defect.detail))
        continuation.yield(
            .logLine("Repair was not started: it would overwrite files that are intact."))
        continuation.yield(.docStatusChanged(.unreliableChecksums))
        continuation.yield(.finished(.success(OperationSummary())))
        return true
    }

    /// Why the engine must not be handed this set, if it must not be.
    ///
    /// A Main packet that lists one File ID twice — or lists it as both recoverable and
    /// non-recovery — makes the vendored engine put ONE source-file object at two indices.
    /// It then counts that file's blocks twice, scans its path on two file threads, and in a
    /// repair walks past the end of its block vectors: a reported SIGSEGV, in-process, which
    /// takes the whole app down, after the repair has already rewritten user files. The native
    /// parser tolerates repeats (`ParSet` keeps the first row), so the roster is the last place
    /// that can refuse the set before the engine opens it.
    static func rejectionReason(for set: Par2RecoverySet) -> String? {
        var seen: Set<MD5Digest> = []
        for id in set.recoveryFileIDs + set.nonRecoveryFileIDs where !seen.insert(id).inserted {
            return
                "this .par2 is malformed: its main packet lists the same file ID more than once"
        }
        return nil
    }

    /// The native parser is the model; the engine is the actuator. Paints the roster so the UI
    /// has rows before the first engine line, and returns what the output parser keys on.
    /// (ARCHITECTURE.md §1.3)
    static func paintRoster(
        anchor: URL, continuation: AsyncStream<EngineEvent>.Continuation
    ) -> Roster {
        if let reason = pathProblem(anchor) {
            continuation.yield(.scanningStarted(totalFiles: 0))
            continuation.yield(.logLine("[err] \(reason)"))
            return Roster(rejection: reason)
        }
        // Every member path the engine will use must pass the guards below, which work on
        // what the native parser read: a set it can't read is never handed to the engine.
        guard let set = try? Par2Parser.loadSet(anchor: anchor) else {
            let reason = "this .par2 file could not be read as a PAR2 recovery set"
            continuation.yield(.scanningStarted(totalFiles: 0))
            continuation.yield(.logLine("[err] \(reason)"))
            return Roster(rejection: reason)
        }
        let parSet = ParSet(par2: set)
        continuation.yield(.scanningStarted(totalFiles: parSet.files.count))
        continuation.yield(.filesDiscovered(parSet.files))
        // Member paths are untrusted too: a set that reaches outside its own folder (or
        // tramples two members onto one file) is refused here, before the engine opens it.
        let names = targetNames(for: set)
        if let reason = rejectionReason(for: set)
            ?? SetMemberPaths.containmentProblem(
                names: names, root: anchor.deletingLastPathComponent())
        {
            continuation.yield(.logLine("[err] \(reason)"))
            return Roster(rejection: reason)
        }
        // A File ID in BOTH lists is refused above; subtracting keeps a stray one from making
        // every line about a real set member "not in set" (the engine treats it as recoverable,
        // since the Main packet stores the recoverable IDs first).
        return Roster(
            fileIDsByName: rosterNames(for: set), blockCounts: blockCounts(for: set),
            duplicateBlockCounts: duplicateBlockCounts(for: set),
            nonRecoveryIDs: Set(set.nonRecoveryFileIDs.map(\.uuid))
                .subtracting(set.recoveryFileIDs.map(\.uuid)),
            targetNames: names, emptyFileDefect: set.emptyFileDefect)
    }

    /// Why the set's own path can't be handed to the engine, if it can't. The engine prints
    /// absolute paths in its output (a whole-file match, an I/O error) and that output is read
    /// line by line, so a line break anywhere in the path would split one line into several,
    /// each read as a line the engine printed: a folder named to look like a verdict could
    /// forge one.
    static func pathProblem(_ anchor: URL) -> String? {
        guard anchor.path.unicodeScalars.contains(where: { $0.value < 0x20 }) else { return nil }
        return "this set's path contains a line break or another control character; "
            + "rename the folder (or the .par2 file) and open it again"
    }

    /// Why the engine must not go on with the target paths it reported, if it must not.
    ///
    /// The guards in `paintRoster` vet the names the native parser read, but the engine reads
    /// the set itself and can come out with other names: it cuts a name at a NUL byte (the
    /// native parser keeps the byte, so `..` followed by NUL reads as a plain name), takes the
    /// set ID from the first packet it loads, and picks each file's description from its own
    /// file order. So the engine reports every target path it will use, after loading the set
    /// and before opening, renaming or creating any of them (vendor patch 18), and this vets
    /// exactly those: the same containment checks, plus no name the roster doesn't have, since
    /// rows painted from one set can't follow a run over another.
    ///
    /// `paths` are the engine's bytes (nil for a null pointer). A name that is not UTF-8 — old
    /// Windows creators write the ANSI code page, so `caf\xE9.mkv` — is compared under the
    /// native parser's own decoding (`engineName(decoding:)`), and is ALSO walked byte for byte
    /// (`rawPathProblem`), because the decoded spelling is a different file on disk: a volume
    /// that stores such a name (HFS+, FAT) keeps it as `caf%E9.mkv`, which no check on
    /// "café.mkv" ever reaches.
    static func engineTargetProblem(
        anchor: URL, basePath: [UInt8]?, paths: [[UInt8]?], expected: [String]
    ) -> String? {
        let anchorPath = anchor.path
        guard let slash = anchorPath.lastIndex(of: "/") else {
            return "the set's folder could not be worked out"
        }
        let folder = Array(anchorPath[...slash].utf8)
        guard basePath == folder else {
            return "the PAR2 engine resolved the set's folder differently from the app"
        }
        var names: [String] = []
        var raw: [(relative: [UInt8], name: String)] = []
        for path in paths {
            guard let path, path.starts(with: folder) else {
                return "this .par2 is unsafe: the PAR2 engine would use a file outside the "
                    + "set’s folder"
            }
            let relative = Array(path.dropFirst(folder.count))
            let name = engineName(decoding: relative)
            names.append(name)
            if String(bytes: relative, encoding: .utf8) == nil { raw.append((relative, name)) }
        }
        if let problem = SetMemberPaths.containmentProblem(
            names: names, root: anchor.deletingLastPathComponent())
            ?? rawPathProblem(raw, among: paths.compactMap { $0 }, folder: folder)
        {
            return problem
        }
        // Fewer is honest: the engine reads only the anchor and `<base>.*.par2` (the parser
        // reads every `*.par2`, any case), and it drops descriptions the parser keeps (a
        // short file whose 16 KiB hash isn't its full hash, a mis-sized verification packet),
        // so a file the roster shows can simply be unknown to it, as before the vet. A name
        // the roster never had is a different set or description from the one painted.
        guard Set(names).isSubset(of: Set(expected)) else {
            return "this .par2 is malformed: its recovery files disagree about which files "
                + "belong to the set"
        }
        return nil
    }

    /// A target name the engine holds, as the native parser spells the same description name:
    /// UTF-8, or else ISO Latin-1 (`Par2Parser.decodeFileDescription`). The engine's par2→local
    /// translation only rewrites ASCII bytes, so decoding its path equals translating the
    /// parser's decoded name.
    static func engineName(decoding bytes: [UInt8]) -> String {
        String(bytes: bytes, encoding: .utf8) ?? String(bytes: bytes, encoding: .isoLatin1)
            ?? String(decoding: bytes, as: UTF8.self)
    }

    /// For target names that are not UTF-8, what the containment checks on their decoded
    /// spelling cannot see, checked on the engine's own bytes with POSIX calls: a symbolic link
    /// on the way to (or at) the path that leads out of the folder or dangles, and another
    /// target that is the same file (`caf\xE9.mkv` and `caf%E9.mkv` are one name on HFS+).
    /// On APFS such a path can't exist (EILSEQ), so this finds nothing there.
    static func rawPathProblem(
        _ raw: [(relative: [UInt8], name: String)], among paths: [[UInt8]], folder: [UInt8]
    ) -> String? {
        guard !raw.isEmpty else { return nil }
        guard let rootReal = realPath(folder) else {
            return "the set's folder could not be worked out"
        }
        for entry in raw {
            let parts = entry.relative.split(separator: UInt8(ascii: "/"))
            var walked = folder
            for (index, part) in parts.enumerated() {
                if index > 0 { walked.append(UInt8(ascii: "/")) }
                walked.append(contentsOf: part)
                guard let mode = lstatMode(walked) else { break }
                guard mode & S_IFMT == S_IFLNK else { continue }
                let isLast = index == parts.count - 1
                guard let real = realPath(walked),
                    isInside(real, rootReal, allowingRoot: !isLast)
                else {
                    return "this .par2 is unsafe: “\(entry.name)” leads through a symbolic "
                        + "link out of the set’s folder"
                }
            }
            guard let mine = fileIdentity(folder + entry.relative) else { continue }
            for other in paths where other != folder + entry.relative {
                if fileIdentity(other) == mine {
                    return "this .par2 is unsafe: it names “\(entry.name)” and “"
                        + engineName(decoding: Array(other.dropFirst(folder.count)))
                        + "”, which are the same file on this disk"
                }
            }
        }
        return nil
    }

    private static func withCPath<T>(_ path: [UInt8], _ body: (UnsafePointer<CChar>) -> T) -> T {
        (path + [0]).withUnsafeBufferPointer { bytes in
            bytes.baseAddress!.withMemoryRebound(to: CChar.self, capacity: bytes.count, body)
        }
    }

    private static func lstatMode(_ path: [UInt8]) -> mode_t? {
        var info = stat()
        return withCPath(path) { lstat($0, &info) } == 0 ? info.st_mode : nil
    }

    private static func fileIdentity(_ path: [UInt8]) -> [UInt64]? {
        var info = stat()
        guard withCPath(path, { lstat($0, &info) }) == 0 else { return nil }
        return [UInt64(bitPattern: Int64(info.st_dev)), info.st_ino]
    }

    private static func realPath(_ path: [UInt8]) -> [UInt8]? {
        guard let resolved = withCPath(path, { realpath($0, nil) }) else { return nil }
        defer { free(resolved) }
        return Array(UnsafeRawBufferPointer(start: resolved, count: strlen(resolved)))
    }

    /// Byte-wise: `path` is `root` itself (when allowed) or below it.
    private static func isInside(_ path: [UInt8], _ root: [UInt8], allowingRoot: Bool) -> Bool {
        if path == root { return allowingRoot }
        let prefix = root.last == UInt8(ascii: "/") ? root : root + [UInt8(ascii: "/")]
        return path.starts(with: prefix)
    }

    /// Source blocks per recovery-set file. Non-recovery files are left out on purpose: no
    /// recovery block can rebuild them, so they never get a "Blocks needed" count.
    static func blockCounts(for set: Par2RecoverySet) -> [UUID: Int] {
        var counts: [UUID: Int] = [:]
        for id in set.recoveryFileIDs {
            guard let description = set.descriptions[id] else { continue }
            counts[id.uuid] = RecoveryMath.sourceBlocks(
                fileSize: description.length, sliceSize: set.sliceSize)
        }
        return counts
    }

    /// Per recovery-set file, how many of its slices carry an MD5+CRC32 pair that occurs more
    /// than once among the set's recovery files (all-zero runs, repeated padding). A scan can
    /// credit such a block to any slot with the same checksums, so the "Blocks needed"
    /// estimate treats these slots differently. Files with none are left out.
    static func duplicateBlockCounts(for set: Par2RecoverySet) -> [UUID: Int] {
        struct Key: Hashable {
            let md5: MD5Digest
            let crc32: UInt32
        }
        let ids = Array(Set(set.recoveryFileIDs))
        var occurrences: [Key: Int] = [:]
        for id in ids {
            for slice in set.sliceChecksums[id] ?? [] {
                occurrences[Key(md5: slice.md5, crc32: slice.crc32), default: 0] += 1
            }
        }
        var counts: [UUID: Int] = [:]
        for id in ids {
            let shared = (set.sliceChecksums[id] ?? []).count {
                (occurrences[Key(md5: $0.md5, crc32: $0.crc32)] ?? 0) > 1
            }
            if shared > 0 { counts[id.uuid] = shared }
        }
        return counts
    }

    /// Which PAR2 run a thread-limit note is for.
    enum LimitedRun { case verify, verifyAndRepair, create }

    /// Says in the par output how the core limit shapes this run, so a slower run is never a
    /// mystery. What turbo actually limits: `nthreads` sizes the recovery-math pool of a
    /// repair or create; every verify pass reads at most two files at a time (`filethreads`),
    /// one at a limit of 1. So a verify-only run at 2 or more is not affected and says
    /// nothing. Silent when the run uses every core (the default).
    static func noteThreadLimit(
        _ threads: UInt32, run: LimitedRun, continuation: AsyncStream<EngineEvent>.Continuation
    ) {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        if let note = threadLimitNote(threads, run: run, cores: cores) {
            continuation.yield(.logLine(note))
        }
    }

    static func threadLimitNote(_ threads: UInt32, run: LimitedRun, cores: Int) -> String? {
        guard threads > 0 else { return nil }
        let source = "(Settings ▸ Other ▸ Limit the CPU cores PAR2 uses)"
        switch run {
        case .verify:
            return threads == 1 ? "Reading one file at a time \(source)." : nil
        case .verifyAndRepair:
            let share = "\(threads) of the \(cores) CPU cores"
            return threads == 1
                ? "Reading one file at a time; a repair computes on \(share) \(source)."
                : "A repair computes on \(share) \(source)."
        case .create:
            return "Computing recovery data on \(threads) of the \(cores) CPU cores \(source)."
        }
    }

    /// Sandbox heads-up: with only a single-file grant the engine cannot read the sibling data
    /// files and would report everything missing. (Folder powerbox flow lives in the UI layer.)
    static func warnIfFolderUnreadable(
        route: SessionRoute, anchor: URL, continuation: AsyncStream<EngineEvent>.Continuation
    ) {
        if route.folderBookmark == nil,
            !FileManager.default.isReadableFile(atPath: anchor.deletingLastPathComponent().path)
        {
            continuation.yield(
                .logLine(
                    "[err] ModernPAR may not have permission to read the set's folder — open the enclosing folder (not just the .par2) and verify again."
                ))
        }
    }

    /// The folder's data files, handed to the engine as extra files to scan — the equivalent
    /// of `par2 r set.par2 *`. This is what powers misnamed/renamed-data detection, including
    /// the engine's own `name.N` backups left by an interrupted repair. PAR metadata files
    /// are excluded (the engine loads those itself), and so are 0-byte files, which the CLI
    /// drops too: turbo's scan of an empty extra file returns without setting its match
    /// result (an uninitialized read that can dereference NULL), and an empty file holds no
    /// blocks to find. A file whose size can't be read is still passed.
    ///
    /// `targetNames` are the names the engine will open as targets (`Roster.targetNames`). An
    /// entry that is the SAME FILE as one of them is dropped: the engine removes a target from
    /// the extras only on an exact path match, so on a case-insensitive volume a file whose
    /// on-disk spelling differs from the set's — `movie.part01.rar` for `Movie.part01.rar`, or
    /// a different Unicode normalization — is scanned twice. Its blocks are then counted twice
    /// ("You have 20 out of 20 data blocks available" with 5 of 10 damaged), the engine calls
    /// the repair possible, and the repair FAILS (engine code 5). Reproduced with the vendored
    /// CLI; dropping the duplicate restores the honest count and the repair succeeds.
    ///
    /// Identity, not spelling, is the test: on a case-SENSITIVE volume those are two different
    /// files and the second one is a real extra file worth scanning. Volumes that do not report
    /// a file identifier simply keep the old behavior.
    ///
    /// Files the engine would read PAR2 packets from are left out (see
    /// `engineLoadsPackets(fromExtraNamed:)`).
    ///
    /// Names containing control characters are left out too. The engine prints an extra file's
    /// name verbatim in its `File: "…"` lines, and the output is split into lines on CR and LF,
    /// so such a name could forge whole engine lines (a found file, a block count, a verdict).
    ///
    /// A set whose members live in subfolders gets each of those folders scanned too (one
    /// level each, never through a symbolic link out of the set's folder): that is where a
    /// renamed member and the engine's `name.1` backup of a damaged one end up.
    static func extraFiles(near anchor: URL, targetNames: [String] = []) -> [URL] {
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey, .fileSizeKey, .fileResourceIdentifierKey,
        ]
        let folder = anchor.deletingLastPathComponent()
        let entries = SetMemberPaths.memberFolders(names: targetNames, root: folder)
            .flatMap { member -> [URL] in
                (try? FileManager.default.contentsOfDirectory(
                    at: member, includingPropertiesForKeys: Array(keys))) ?? []
            }
        guard !entries.isEmpty else { return [] }
        let targetIDs: [any NSObjectProtocol] = targetNames.compactMap { name in
            try? folder.appendingPathComponent(name)
                .resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        }
        return entries.filter { url in
            guard let values = try? url.resourceValues(forKeys: keys),
                values.isRegularFile == true, values.fileSize != 0
            else { return false }
            if let id = values.fileResourceIdentifier,
                targetIDs.contains(where: { $0.isEqual(id) })
            {
                return false
            }
            if url.lastPathComponent.unicodeScalars.contains(where: {
                $0.value < 0x20 || $0.value == 0x7F
            }) {
                return false
            }
            if engineLoadsPackets(fromExtraNamed: url.lastPathComponent) { return false }
            let ext = url.pathExtension.lowercased()
            return ext != "par2" && ext != "par"
        }.sorted { $0.path < $1.path }
    }

    /// The engine's own test for an extra file it reads PAR2 packets from rather than scans
    /// for data: its name contains ".par2" or ".PAR2" (par2repairer.cpp NameContainsPar2,
    /// vendor patch 10). The native parser reads only the set's `*.par2` files, so a
    /// description in `x.par2.dat` would reach the engine without the member-path guard ever
    /// seeing it — a member path through a symbolic link out of the folder, say. Such files
    /// are never passed. A renamed volume (`set.vol03+04.par2.1`) is left out with them: its
    /// recovery blocks were never counted by the app either; renaming it back to end in
    /// `.par2` makes it part of the set again.
    static func engineLoadsPackets(fromExtraNamed name: String) -> Bool {
        name.contains(".par2") || name.contains(".PAR2")
    }

    /// The names the engine opens as target files: each described file's Description-packet
    /// (ASCII-field) name after the par2→local translation. Deliberately NOT the Unicode
    /// display names — a file sitting at a display name is a different file to the engine, and
    /// its blocks are real credit.
    static func targetNames(for set: Par2RecoverySet) -> [String] {
        (set.recoveryFileIDs + set.nonRecoveryFileIDs).compactMap { id in
            set.descriptions[id].map { engineDisplayName(for: $0.asciiName) }
        }
    }

    /// Builds the roster map keyed by the names the ENGINE will print: the Description-packet
    /// (ASCII-field) name passed through the engine's par2→local translation — on macOS,
    /// backslashes become '/' and control bytes become %XX (descriptionpacket.cpp,
    /// TranslateFilenameFromPar2ToLocal at nlNormal). The display (Unicode) name is also
    /// mapped as a fallback. Ambiguous names (two files translating to one string) are
    /// dropped entirely so no row receives another file's events.
    static func rosterNames(for set: Par2RecoverySet) -> [String: UUID] {
        var map: [String: UUID] = [:]
        var ambiguous: Set<String> = []
        func insert(_ name: String, _ id: UUID) {
            if let existing = map[name], existing != id {
                ambiguous.insert(name)
            } else {
                map[name] = id
            }
        }
        for id in set.recoveryFileIDs + set.nonRecoveryFileIDs {
            guard let description = set.descriptions[id] else { continue }
            insert(engineDisplayName(for: description.asciiName), description.fileID.uuid)
            insert(description.preferredName, description.fileID.uuid)
        }
        for name in ambiguous {
            map.removeValue(forKey: name)
        }
        return map
    }

    /// The name the engine prints and opens for a Description-packet name: the par2→local
    /// translation in `Par2LocalName` (shared with the file list, which must find the same
    /// file). Without its path guards the roster key for such a file never matches the name the
    /// engine prints, so its row gets no status and no blocks-needed count, and a repair that
    /// restores it reports nothing repaired.
    static func engineDisplayName(for asciiName: String) -> String {
        Par2LocalName.translate(asciiName)
    }

    /// Maps the engine result (libpar2 `Result` — identical numeric values for the shim enum
    /// and the CLI exit code) plus the parser's tallies into the stream's terminal events.
    static func finish(
        code: Int32,
        wasCancelled: Bool,
        bridge: LineBridge,
        continuation: AsyncStream<EngineEvent>.Continuation
    ) {
        if wasCancelled {
            continuation.yield(.finished(.failure(.cancelled)))
            return
        }
        switch code {
        case 0:  // eSuccess
            continuation.yield(
                .finished(.success(OperationSummary(repaired: bridge.repairedCount))))
        case 1:  // eRepairPossible (verify-only run on a repairable set)
            continuation.yield(
                .finished(.success(OperationSummary(stillMissing: bridge.recoverableCount))))
        case 2:  // eRepairNotPossible
            continuation.yield(
                .finished(.success(OperationSummary(stillMissing: bridge.unrecoverableCount))))
        case 5:  // eRepairFailed — the parser settled rows/doc status from "Repair Failed."
            continuation.yield(
                .finished(
                    .failure(
                        .engine(
                            code: code,
                            message: "repair completed but files are still damaged"))))
        default:
            continuation.yield(.docStatusChanged(.internalError))
            continuation.yield(
                .finished(
                    .failure(
                        .engine(
                            code: code,
                            // The engine says why it refused a set (patches 8 and 17) on its
                            // error stream; that beats a bare "failed" in the window.
                            message: bridge.lastErrorLine ?? "par2 engine failed"))))
        }
    }
}
