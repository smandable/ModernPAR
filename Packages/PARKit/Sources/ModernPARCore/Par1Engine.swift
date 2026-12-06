import CryptoKit
import Foundation

/// Native PAR1 verify/repair — the replacement for MacPAR deLuxe's Intel-only `par` helper,
/// built on `Par1RS` (GF(2⁸) math pinned byte-for-byte against that binary's parity).
/// Streams the same `EngineEvent`s as the PAR2 engines so the window renders both formats
/// with identical machinery. (ROADMAP Phase 8; docs/research/03 §6)
///
/// Shape mirrors the other engines: hot stream, blocking drive on a private serial queue,
/// cooperative cancellation via a token the loops poll. PAR1 work is pure Swift file I/O +
/// table lookups — no global state — but runs serialize anyway so two windows never hash
/// the same disk concurrently.
public final class Par1Engine: PAR2Engine, Sendable {
    /// How many files one run may hold open at once (`Par1FilePool`).
    let openFileBudget: Int
    /// The most files a run of this engine held open at once, for the tests.
    let openFileStats = Par1OpenFileStats()

    /// Test seams (`Par1TestHooks`); empty in the app.
    let hooks: Par1TestHooks

    public convenience init() { self.init(openFileBudget: Par1FilePool.defaultBudget) }

    init(openFileBudget: Int, hooks: Par1TestHooks = Par1TestHooks()) {
        self.openFileBudget = openFileBudget
        self.hooks = hooks
    }

    private static let queue = DispatchQueue(
        label: "org.modernpar.par1-engine", qos: .userInitiated)

    /// Whole-file processing happens in chunks of this size (verify hashing and RS repair).
    static let chunkSize = 1 << 20

    public func run(_ route: SessionRoute) -> AsyncStream<EngineEvent> {
        AsyncStream { continuation in
            let token = Par1CancelToken()
            continuation.onTermination = { _ in token.cancel() }
            let budget = openFileBudget
            let stats = openFileStats
            let hooks = hooks
            Self.queue.async {
                EngineDrainRegistry.shared.enter()
                defer { EngineDrainRegistry.shared.leave() }
                let pool = Par1FilePool(budget: budget, stats: stats)
                Self.execute(
                    route: route, pool: pool, hooks: hooks, token: token,
                    continuation: continuation)
                continuation.finish()
            }
        }
    }

    // MARK: - Blocking drive (engine queue)

    private static func execute(
        route: SessionRoute,
        pool: Par1FilePool,
        hooks: Par1TestHooks,
        token: Par1CancelToken,
        continuation: AsyncStream<EngineEvent>.Continuation
    ) {
        guard route.mode == .verifyRepair else {
            continuation.yield(.finished(.failure(.notImplemented)))
            return
        }
        var scopeStops: [URL] = []
        defer { for url in scopeStops { url.stopAccessingSecurityScopedResource() } }
        if let data = route.folderBookmark, let folder = try? ScopedAccess.resolve(data),
            folder.didStart
        {
            scopeStops.append(folder.url)
        }
        var anchor: URL?
        if let data = route.anchorBookmark, let resolved = try? ScopedAccess.resolve(data) {
            anchor = resolved.url
            if resolved.didStart { scopeStops.append(resolved.url) }
        }
        guard let anchor else {
            continuation.yield(
                .finished(.failure(.launchFailed("session has no anchor bookmark"))))
            return
        }

        do {
            let set = try Par1SetContext(
                anchor: anchor, continuation: continuation)
            try verifyAndRepair(
                set: set, autoRepair: route.autoRepair,
                assumeVerified: Set(route.assumeVerifiedNames ?? []),
                pool: pool, hooks: hooks, token: token, continuation: continuation)
        } catch is CancellationError {
            continuation.yield(.finished(.failure(.cancelled)))
        } catch let error as EngineError {
            continuation.yield(.finished(.failure(error)))
        } catch {
            continuation.yield(.docStatusChanged(.notValid))
            continuation.yield(.logLine("Could not process the PAR1 set: \(error)"))
            continuation.yield(
                .finished(.failure(.launchFailed("the PAR1 set could not be read"))))
        }
    }

    // MARK: - Verify → verdict → repair

    private static func verifyAndRepair(
        set: Par1SetContext,
        autoRepair: Bool,
        assumeVerified: Set<String>,
        pool: Par1FilePool,
        hooks: Par1TestHooks,
        token: Par1CancelToken,
        continuation: AsyncStream<EngineEvent>.Continuation
    ) throws {
        continuation.yield(.scanningStarted(totalFiles: set.roster.count))
        continuation.yield(.filesDiscovered(set.rows.map(\.entry)))
        continuation.yield(.docStatusChanged(.checking))
        let swept = Par1RecoveryTemps.sweep(set.folder)
        if swept > 0 {
            continuation.yield(
                .logLine(
                    "Removed \(swept) unfinished \(swept == 1 ? "file" : "files") left in this folder by an earlier repair that was stopped."
                ))
        }

        // ── Verify ──────────────────────────────────────────────────────────────────────
        var outcomes: [Par1FileOutcome] = []
        let totalBytes = max(1, set.roster.reduce(UInt64(0)) { $0 &+ $1.fileSize })
        var hashedBytes: UInt64 = 0
        for (index, file) in set.roster.enumerated() {
            try token.checkCancelled()
            let url = set.folder.appendingPathComponent(file.name)
            let row = set.rows[index]
            // Retry skips files this session already verified OK — unless they vanished or
            // changed size since (then the skip would lie). (ROADMAP Phase 8 exit criterion)
            if assumeVerified.contains(file.name),
                let size = fileSize(at: url), size == file.fileSize
            {
                outcomes.append(.init(file: file, state: .ok))
                continuation.yield(.fileStatusChanged(id: row.entry.id, status: .ok))
                hashedBytes &+= file.fileSize
                continuation.yield(
                    .overallProgress(fraction: Double(hashedBytes) / Double(totalBytes) * 0.5))
                continue
            }
            continuation.yield(.fileStatusChanged(id: row.entry.id, status: .checking))
            guard fileSize(at: url) != nil else {
                outcomes.append(.init(file: file, state: .missing))
                continue
            }
            let md5: MD5Digest
            do {
                md5 = try hashFile(at: url, token: token) { chunkBytes in
                    hashedBytes &+= UInt64(chunkBytes)
                    continuation.yield(
                        .overallProgress(fraction: Double(hashedBytes) / Double(totalBytes) * 0.5))
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // One file that cannot be read is damaged as far as the set is concerned; the
                // rest of the set is still checked.
                continuation.yield(
                    .logLine(
                        "\"\(file.name)\" could not be read: \(error.localizedDescription)"))
                outcomes.append(.init(file: file, state: .corrupt))
                continue
            }
            outcomes.append(
                .init(file: file, state: md5 == file.fileMD5 ? .ok : .corrupt))
        }

        // Renamed detection: a non-roster file in the folder whose MD5 matches a bad
        // entry's roster MD5 ("is a match for" — same semantics as the PAR2 path). Never
        // against names that may be garbled: the "match" would be the file's real name.
        if set.namesTrusted {
            try detectRenames(set: set, outcomes: &outcomes, token: token)
        }

        // ── Verdict ─────────────────────────────────────────────────────────────────────
        // The recovery indices are positions among IN-SET files in roster order — that is
        // what the parity was computed over (pinned against the Intel binary).
        let inSet = outcomes.enumerated().filter { $0.element.file.isInParitySet }
        let badInSet = inSet.filter { $0.element.state.needsRecovery }
        let renamedCount = outcomes.filter { $0.state.isRenamed }.count
        let badNonContributing = outcomes.filter {
            !$0.file.isInParitySet && $0.state.needsRecovery
        }

        let recoverable: Bool
        var decoder: Par1RS.Decoder?
        if badInSet.isEmpty {
            recoverable = true
        } else if !set.namesTrusted {
            recoverable = false
        } else if badInSet.count <= set.volumes.count {
            var position = 0
            var missingPositions: [Int] = []
            var intactPositions: [Int] = []
            for (_, outcome) in inSet {
                position += 1
                if outcome.state.needsRecovery {
                    missingPositions.append(position)
                } else {
                    intactPositions.append(position)
                }
            }
            decoder = Par1RS.Decoder(
                missing: missingPositions, intact: intactPositions,
                availableVolumes: set.volumes.map(\.number).sorted(),
                fileCount: inSet.count)
            recoverable = decoder != nil
        } else {
            recoverable = false
        }

        publishStatuses(
            set: set, outcomes: outcomes, recoverable: recoverable,
            continuation: continuation)

        if badInSet.isEmpty && renamedCount == 0 {
            if badNonContributing.isEmpty {
                continuation.yield(.docStatusChanged(.allFilesOK))
                continuation.yield(.logLine("All files are correct."))
            } else {
                // DocStatus13: every in-set file is fine; what's missing never contributed
                // to the parity data and cannot be rebuilt from it.
                continuation.yield(.docStatusChanged(.onlyNonRecoverableMissing))
                continuation.yield(
                    .logLine(
                        "\(badNonContributing.count) file(s) that did not contribute to the parity data are missing or damaged."
                    ))
            }
            continuation.yield(.overallProgress(fraction: 1))
            continuation.yield(.finished(.success(OperationSummary())))
            return
        }

        guard recoverable else {
            if !set.namesTrusted {
                continuation.yield(.docStatusChanged(.cannotRestore))
                continuation.yield(
                    .logLine(
                        "Cannot restore: the PAR file is damaged, so the names of the files to rebuild are not known. Nothing was renamed or rebuilt; an intact copy of the .par or of a parity volume would allow a repair."
                    ))
            } else if badInSet.count > set.volumes.count {
                let needed = badInSet.count - set.volumes.count
                continuation.yield(.docStatusChanged(.needMoreFiles(count: needed)))
                continuation.yield(
                    .logLine(
                        "Cannot restore: \(badInSet.count) file(s) need recovery but only \(set.volumes.count) parity volume(s) are available."
                    ))
            } else {
                // Enough volumes, but the spec's Vandermonde submatrix is singular for this
                // index combination — a known PAR1/Plank construction flaw, not our bug.
                continuation.yield(.docStatusChanged(.cannotRestore))
                continuation.yield(
                    .logLine(
                        "Cannot restore: this combination of damaged files and parity volumes is not solvable (a PAR1 format limitation)."
                    ))
            }
            continuation.yield(.finished(.success(OperationSummary())))
            return
        }

        guard autoRepair else {
            continuation.yield(.docStatusChanged(.repairNeeded))
            continuation.yield(.logLine("Repair is possible."))
            continuation.yield(.finished(.success(OperationSummary())))
            return
        }

        // ── Repair ──────────────────────────────────────────────────────────────────────
        continuation.yield(.docStatusChanged(.repairing))
        // A repair that fails is a failed repair of a valid set, whatever the cause — a disk
        // that is full or read-only, a file that went away — never an invalid set.
        var committing = false
        do {
            try repair(
                set: set, outcomes: outcomes, decoder: decoder,
                badInSet: badInSet.map(\.offset), committing: &committing,
                pool: pool, hooks: hooks, token: token, continuation: continuation)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let reason = Par1RepairFailure.reason(for: error)
            continuation.yield(.docStatusChanged(.cannotRestore))
            continuation.yield(
                .logLine(
                    committing
                        ? "The repair stopped part way: \(reason). The changes listed above were made."
                        : "The repair could not finish: \(reason). Nothing in the folder was changed."
                ))
            throw EngineError.engine(code: 6, message: reason)
        }

        let recoveredAny = !badInSet.isEmpty
        let renamedAny = renamedCount > 0
        let final: DocStatus
        if recoveredAny {
            final = renamedAny ? .restoredWithRenames : .restoredSuccessfully
        } else if badNonContributing.isEmpty {
            final = .allFilesOKWithRenames  // rename-only repair (DocStatus6)
        } else {
            // Renames happened but non-contributing files are still missing (DocStatus14).
            final = .onlyNonRecoverableMissingWithRenames
        }
        continuation.yield(.overallProgress(fraction: 1))
        continuation.yield(.docStatusChanged(final))
        continuation.yield(.finished(.success(OperationSummary())))
    }

    /// Publishes per-file statuses once the set-level verdict (recoverable or not) is known —
    /// PAR1 recoverability is a set-level fact, exactly like the PAR2 path.
    private static func publishStatuses(
        set: Par1SetContext,
        outcomes: [Par1FileOutcome],
        recoverable: Bool,
        continuation: AsyncStream<EngineEvent>.Continuation
    ) {
        for (index, outcome) in outcomes.enumerated() {
            let id = set.rows[index].entry.id
            let status: FileStatus
            switch outcome.state {
            case .ok:
                status = outcome.file.isInParitySet ? .ok : .notInSet
            case .renamed(let from):
                status = .renamed(from: from)
            case .missing:
                status =
                    outcome.file.isInParitySet
                    ? (recoverable ? .recoverableMissing : .unrecoverableMissing)
                    : .unrecoverableMissing
            case .corrupt:
                status =
                    outcome.file.isInParitySet
                    ? (recoverable ? .recoverableCorrupt : .unrecoverableCorrupt)
                    : .unrecoverableCorrupt
            }
            continuation.yield(.fileStatusChanged(id: id, status: status))
            // A PAR1 volume is exactly one recovery block covering every in-set file, and a
            // file is one unit of the parity math — a damaged or missing in-set file needs one
            // block. Non-contributing files can never be rebuilt from parity: no count.
            if outcome.file.isInParitySet, outcome.state.needsRecovery {
                continuation.yield(.fileBlocksNeeded(id: id, blocks: 1))
            }
        }
    }

    private static func detectRenames(
        set: Par1SetContext,
        outcomes: inout [Par1FileOutcome],
        token: Par1CancelToken
    ) throws {
        guard outcomes.contains(where: { $0.state.needsRecovery }) else { return }
        let rosterNames = Set(set.roster.map { $0.name.lowercased() })
        // An MD5 match implies size equality — never hash a candidate whose size cannot
        // match any bad entry (the folder may hold the multi-GB extracted payload, and
        // grinding through it here looks like a hang). (Phase 8 review)
        let neededSizes = Set(
            outcomes.lazy.filter { $0.state.needsRecovery }.map(\.file.fileSize))
        guard
            let entries = try? FileManager.default.contentsOfDirectory(
                at: set.folder, includingPropertiesForKeys: [.isRegularFileKey])
        else { return }
        var candidateHashes: [(url: URL, md5: MD5Digest)] = []
        for url in entries {
            try token.checkCancelled()
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                !rosterNames.contains(url.lastPathComponent.lowercased()),
                !Par1SetContext.isParArtifact(url),
                let size = fileSize(at: url), neededSizes.contains(size)
            else { continue }
            guard let md5 = try? hashFile(at: url, token: token, onChunk: { _ in }) else {
                continue
            }
            candidateHashes.append((url, md5))
        }
        guard !candidateHashes.isEmpty else { return }
        var claimed = Set<URL>()
        for index in outcomes.indices where outcomes[index].state.needsRecovery {
            if let match = candidateHashes.first(where: {
                $0.md5 == outcomes[index].file.fileMD5 && !claimed.contains($0.url)
            }) {
                claimed.insert(match.url)
                outcomes[index].state = .renamed(from: match.url.lastPathComponent)
            }
        }
    }

    /// Repairs in three steps, and the folder changes only in the last:
    ///
    /// 1. Check: every renamed file, intact source file and parity volume the run needs opens,
    ///    and every damaged file gets a hidden temporary file beside it.
    /// 2. Rebuild: the damaged files are computed into those temporaries, which must then
    ///    match the roster's checksums.
    /// 3. Commit: renamed files get their roster names back, and each rebuilt file moves into
    ///    place, whatever occupied its name moving aside as `name.1`.
    ///
    /// A failure or a cancel in step 1 or 2 deletes the temporaries and leaves the folder as
    /// it was found. Step 3 makes only renames and moves within the folder, does not stop for
    /// a cancel, and logs each move as it happens; if one fails, the moves before it stand
    /// and are in the log.
    private static func repair(
        set: Par1SetContext,
        outcomes: [Par1FileOutcome],
        decoder: Par1RS.Decoder?,
        badInSet: [Int],
        committing: inout Bool,
        pool: Par1FilePool,
        hooks: Par1TestHooks,
        token: Par1CancelToken,
        continuation: AsyncStream<EngineEvent>.Continuation
    ) throws {
        defer { pool.closeAll() }
        let renames: [(from: String, file: Par1FileEntry)] = outcomes.compactMap {
            guard case .renamed(let from) = $0.state else { return nil }
            return (from, $0.file)
        }

        // ── 1. Check ──────────────────────────────────────────────────────────────────
        // Every name the commit step will create must fit this disk, and the damaged files
        // it will move aside get their backup names now.
        let targets = badInSet.map { outcomes[$0].file }
        let targetNames = renames.map(\.file.name) + targets.map(\.name)
        var planner = Par1NamePlanner(folder: set.folder, reserving: targetNames)
        if let long = targetNames.first(where: { !planner.fits($0) }) {
            continuation.yield(
                .logLine(
                    "\"\(long)\" is longer than a file name on this disk can be, so it cannot be restored here."
                ))
            throw EngineError.engine(
                code: 7, message: "a file name in the set is too long for this disk")
        }
        var backups: [String: String] = [:]
        for name in targetNames {
            let path = set.folder.appendingPathComponent(name).path
            if (try? FileManager.default.attributesOfItem(atPath: path)) != nil {
                backups[name] = planner.backupName(for: name)
            }
        }
        for rename in renames {
            let source = set.folder.appendingPathComponent(rename.from)
            do {
                try pool.withHandle(source, mode: .read) { _ in }
            } catch {
                continuation.yield(
                    .logLine(
                        "Could not read \"\(rename.from)\" to rename it to \"\(rename.file.name)\": \(error.localizedDescription)"
                    ))
                throw EngineError.engine(code: 1, message: "a misnamed file could not be renamed")
            }
        }

        // Rebuilds not yet placed when the run ends are deleted: their damaged originals
        // were never moved, so the folder holds what it held, and the next repair rebuilds
        // them again. Only a rebuild whose original was already moved aside is kept (below).
        var writers: [Par1RecoveryWriter] = []
        defer { for writer in writers { writer.discardIfUnfinished() } }
        if let decoder, !badInSet.isEmpty {
            // Sources: intact in-set files (per the decoder's positions) and the used volumes,
            // read where they are now — a renamed file under the name it was found with.
            let inSetFiles = outcomes.filter { $0.file.isInParitySet }
            let paddedSize = inSetFiles.map(\.file.fileSize).max() ?? 0
            var intactReaders: [Int: Par1ChunkReader] = [:]
            var position = 0
            for outcome in inSetFiles {
                position += 1
                guard !outcome.state.needsRecovery else { continue }
                var name = outcome.file.name
                if case .renamed(let from) = outcome.state { name = from }
                intactReaders[position] = Par1ChunkReader(
                    url: set.folder.appendingPathComponent(name),
                    dataOffset: 0, dataSize: outcome.file.fileSize, pool: pool)
            }
            var volumeReaders: [Int: Par1ChunkReader] = [:]
            for volume in set.volumes where decoder.usedVolumes.contains(volume.number) {
                volumeReaders[volume.number] = Par1ChunkReader(
                    url: volume.url, dataOffset: volume.dataOffset, dataSize: volume.dataSize,
                    pool: pool)
            }
            for reader in Array(intactReaders.values) + Array(volumeReaders.values) {
                try reader.checkReadable()
            }
            for file in targets {
                writers.append(
                    try Par1RecoveryWriter(
                        finalURL: set.folder.appendingPathComponent(file.name),
                        size: file.fileSize, expectedMD5: file.fileMD5, pool: pool))
            }

            // ── 2. Rebuild ────────────────────────────────────────────────────────────
            // Everything streams in chunks against the ONE inverted matrix.
            var offset: UInt64 = 0
            while offset < paddedSize {
                try token.checkCancelled()
                let length = Int(min(UInt64(chunkSize), paddedSize - offset))
                var intactChunks: [Int: [UInt8]] = [:]
                for (pos, reader) in intactReaders {
                    intactChunks[pos] = try reader.readChunk(length: length)
                }
                var volumeChunks: [Int: [UInt8]] = [:]
                for (number, reader) in volumeReaders {
                    volumeChunks[number] = try reader.readChunk(length: length)
                }
                guard
                    let recovered = decoder.recoverChunk(
                        intactChunks: intactChunks, volumeChunks: volumeChunks,
                        chunkSize: length)
                else {
                    throw EngineError.engine(
                        code: 2, message: "the recovery data could not be combined")
                }
                for (writer, chunk) in zip(writers, recovered) {
                    try writer.append(chunk)
                }
                offset += UInt64(length)
                continuation.yield(
                    .overallProgress(
                        fraction: 0.5 + Double(offset) / Double(max(1, paddedSize)) * 0.5))
            }
            for (writer, file) in zip(writers, targets) {
                guard try !writer.seal(hooks: hooks) else { continue }
                continuation.yield(
                    .logLine(
                        "Recovered data for \"\(file.name)\" failed its checksum — the parity volumes do not match these files."
                    ))
                throw EngineError.engine(
                    code: 3, message: "the rebuilt data does not match the set's checksums")
            }
        }
        try token.checkCancelled()
        pool.closeAll()

        // ── 3. Commit ─────────────────────────────────────────────────────────────────
        // If a move fails, the file moved aside for it goes back; a rebuilt file whose
        // original cannot go back is kept beside it, so the folder never ends up with the
        // original moved aside and its verified replacement deleted.
        committing = true
        let manager = FileManager.default
        func moveAside(_ url: URL) throws -> URL? {
            let name = url.lastPathComponent
            guard (try? manager.attributesOfItem(atPath: url.path)) != nil else { return nil }
            let backup = set.folder.appendingPathComponent(
                backups[name] ?? planner.backupName(for: name))
            try Self.move(url, asideTo: backup, continuation: continuation)
            return backup
        }
        func putBack(_ backup: URL, to url: URL) -> Bool {
            do {
                try manager.moveItem(at: backup, to: url)
                continuation.yield(
                    .logLine("Put the damaged \"\(url.lastPathComponent)\" back where it was."))
                return true
            } catch {
                continuation.yield(
                    .logLine(
                        "Could not put the damaged \"\(url.lastPathComponent)\" back: \(error.localizedDescription). It is still \"\(backup.lastPathComponent)\"."
                    ))
                return false
            }
        }
        for rename in renames {
            let source = set.folder.appendingPathComponent(rename.from)
            let target = set.folder.appendingPathComponent(rename.file.name)
            // The target name is bad (missing/corrupt) or this entry would not be renamed;
            // a lingering corrupt file under the roster name moves aside as a .1 backup.
            let backup = try moveAside(target)
            do {
                try manager.moveItem(at: source, to: target)
                continuation.yield(
                    .logLine("Renamed \"\(rename.from)\" to \"\(rename.file.name)\"."))
            } catch {
                continuation.yield(
                    .logLine(
                        "Could not rename \"\(rename.from)\" to \"\(rename.file.name)\": \(error.localizedDescription)"
                    ))
                if let backup { _ = putBack(backup, to: target) }
                throw EngineError.engine(code: 1, message: "a misnamed file could not be renamed")
            }
        }
        // ANYTHING still occupying a repair target's roster path moves aside as a .1 backup
        // (the PAR2 engine's convention) — corrupt originals, but also e.g. a DIRECTORY
        // squatting on a "missing" file's name, which must never be deleted to land the
        // recovered file. (Phase 8 review: removeItem on a directory is recursive.)
        for (writer, file) in zip(writers, targets) {
            let backup = try moveAside(writer.finalURL)
            hooks.beforePlacingRebuild?(writer.finalURL)
            do {
                try writer.commit()
            } catch {
                continuation.yield(
                    .logLine(
                        "Could not put the restored \"\(file.name)\" in place: \(error.localizedDescription)"
                    ))
                if let backup, !putBack(backup, to: writer.finalURL) {
                    writer.keep(as: planner.keptName(for: file.name), continuation: continuation)
                }
                throw EngineError.engine(
                    code: 3, message: "a restored file could not be put in place")
            }
            continuation.yield(.logLine("Restored \"\(file.name)\"."))
        }
        for index in badInSet {
            continuation.yield(
                .fileStatusChanged(id: set.rows[index].entry.id, status: .recovered))
        }
    }

    /// Moves whatever occupies `url` (a file, a link, a folder) to `backup`, and logs it only
    /// once it has moved. Never replaces: a backup name taken since it was chosen fails.
    private static func move(
        _ url: URL, asideTo backup: URL, continuation: AsyncStream<EngineEvent>.Continuation
    ) throws {
        do {
            try FileManager.default.moveItem(at: url, to: backup)
        } catch {
            continuation.yield(
                .logLine(
                    "Could not move the damaged \"\(url.lastPathComponent)\" aside: \(error.localizedDescription)"
                ))
            throw EngineError.engine(code: 5, message: "a damaged file could not be moved aside")
        }
        continuation.yield(
            .logLine(
                "Moved the damaged \"\(url.lastPathComponent)\" aside as \"\(backup.lastPathComponent)\"."
            ))
    }

    // MARK: - Hashing / small helpers

    private static func hashFile(
        at url: URL, token: Par1CancelToken, onChunk: (Int) -> Void
    ) throws -> MD5Digest {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = Insecure.MD5()
        while true {
            try token.checkCancelled()
            guard let data = try handle.read(upToCount: chunkSize), !data.isEmpty else { break }
            hasher.update(data: data)
            onChunk(data.count)
        }
        return MD5Digest(bytes: Data(hasher.finalize()))!
    }

    /// The size of the regular file at `url`, nil when there is none. A protected file may
    /// be a symbolic link to its data: it is checked through the link, like any reader would.
    private static func fileSize(at url: URL) -> UInt64? {
        let target = url.resolvingSymlinksInPath()
        guard let values = try? target.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
            values.isRegularFile == true, let size = values.fileSize
        else { return nil }
        return UInt64(size)
    }
}

// MARK: - Set context (index + discovered volumes)

/// Everything the engine learned from the anchor and the folder scan: the roster (from the
/// anchor — index and volumes carry the identical file list) and the set's usable parity
/// volumes, matched by SET HASH so renamed volume files still count. Emits the Pnn
/// introspection log lines (the original's `PxxFileStatus` vocabulary) as it scans.
private struct Par1SetContext {
    struct Volume {
        let url: URL
        let number: Int
        let dataOffset: UInt64
        let dataSize: UInt64
    }
    struct Row {
        let entry: FileEntry
    }

    let folder: URL
    let roster: [Par1FileEntry]
    let rows: [Row]
    let volumes: [Volume]
    /// False when the roster came from a file whose control hash fails and no intact copy
    /// was found: its names may be garbled, so nothing is renamed or rebuilt by them.
    let namesTrusted: Bool

    init(anchor: URL, continuation: AsyncStream<EngineEvent>.Continuation) throws {
        // Streamed: a `.pNN` anchor is as large as the largest protected file.
        let anchorArchive = try Par1Parser.parse(fileURL: anchor)
        let folder = anchor.deletingLastPathComponent()
        self.folder = folder
        // The control hash is the only check that covers the names (the set hash covers just
        // the protected files' checksums): one flipped bit in a name would have a repair
        // rename an intact file to the garbled name. A damaged anchor's roster is replaced by
        // an intact sibling's; with none, its names are used for checking only.
        var archive = anchorArchive
        var namesTrusted = true
        if !anchorArchive.controlHashVerified {
            if let sibling = Par1SetContext.intactSibling(
                of: anchor, setHash: anchorArchive.setHash, in: folder)
            {
                archive = sibling.archive
                continuation.yield(
                    .logLine(
                        "\(anchor.lastPathComponent) is damaged; its file list was read from \(sibling.url.lastPathComponent) instead."
                    ))
            } else if anchorArchive.setHashVerified {
                namesTrusted = false
                continuation.yield(
                    .logLine(
                        "\(anchor.lastPathComponent) is damaged and no other file of the set is intact, so the file names it lists cannot be trusted. Files are checked, but none will be renamed or rebuilt."
                    ))
            } else {
                continuation.yield(.docStatusChanged(.notValid))
                continuation.yield(
                    .logLine("The PAR file's control hash does not match — the file is damaged."))
                throw EngineError.launchFailed("damaged PAR1 index")
            }
        }
        self.namesTrusted = namesTrusted
        self.roster = archive.files
        self.rows = archive.files.enumerated().map { index, file in
            var indexLE = Data(count: 8)
            for i in 0..<8 {
                indexLE[i] = UInt8(truncatingIfNeeded: UInt64(index) >> (8 * UInt64(i)))
            }
            let rowID = MD5Digest.hash(parts: [file.fileMD5.bytes, Data(file.name.utf8), indexLE])
            return Row(
                entry: FileEntry(
                    id: rowID.uuid, name: file.name, sizeBytes: file.fileSize,
                    status: file.isInParitySet ? .pending : .notInSet))
        }

        // Volume discovery: every PAR1-looking sibling whose SET HASH matches, probed by
        // STREAMING (header read + chunked control-hash MD5) — a volume's data area is the
        // size of the largest protected file, and loading every sibling whole spikes memory
        // by gigabytes on big sets. The volume's file list is never needed (the anchor's
        // roster rules). (Phase 8 review)
        let largest = archive.filesInParitySet.map(\.fileSize).max() ?? 0
        var found: [Volume] = []
        var seenNumbers = Set<Int>()
        // Every file of this set on disk (the anchor, and any sibling carrying its set hash),
        // usable or not: none of them can also be a file the set protects.
        var memberNames = [anchor.lastPathComponent]
        let siblings =
            (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
        for url in siblings.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard Par1SetContext.isParArtifact(url),
                let probe = Par1SetContext.probeVolume(at: url, expectedSetHash: archive.setHash)
            else { continue }
            let name = url.lastPathComponent
            memberNames.append(name)
            guard probe.volumeNumber > 0 else { continue }  // the index itself
            // volumeNumber is an UNTRUSTED 64-bit header field: PAR1 caps total entities at
            // 255, so anything above is invalid — and converting it unchecked would trap
            // (and a huge-but-fitting value would overflow the Vandermonde exponent).
            // (Phase 8 review)
            guard probe.volumeNumber <= UInt64(Par1RS.maxEntities) else {
                continuation.yield(.logLine("\(name): invalid volume number — ignored."))
                continue
            }
            guard probe.controlHashVerified else {
                continuation.yield(.logLine("\(name): damaged parity volume — ignored."))
                continue
            }
            guard probe.dataSize >= largest else {
                // PxxFileStatus2: a volume whose data area cannot cover the files.
                continuation.yield(.logLine("\(name): contains no recovery blocks — ignored."))
                continue
            }
            let number = Int(probe.volumeNumber)
            guard seenNumbers.insert(number).inserted else {
                // PxxFileStatus3: same parity twice helps nobody.
                continuation.yield(
                    .logLine("\(name): contains duplicate recovery blocks — ignored."))
                continue
            }
            // PxxFileStatus4/5: a PAR1 volume carries exactly one recovery block (its row of
            // the Vandermonde system) covering every in-set file.
            continuation.yield(
                .logLine(
                    "\(name): valid parity volume #\(number) — contains 1 recovery block for \(archive.filesInParitySet.count) file(s)."
                ))
            found.append(
                Volume(
                    url: url, number: number, dataOffset: probe.dataOffset,
                    dataSize: probe.dataSize))
        }
        self.volumes = found

        // A roster name that is one of the set's own PAR files: a repair would move the index
        // or a volume aside as "damaged" and then read parity from a file that is gone.
        let ownFiles = Set(memberNames.map(Par1Parser.collisionKey))
        if let clash = roster.first(where: { ownFiles.contains(Par1Parser.collisionKey($0.name)) })
        {
            continuation.yield(.docStatusChanged(.notValid))
            continuation.yield(
                .logLine(
                    "The PAR file lists “\(clash.name)”, one of the set's own PAR files, as a file to protect — the file is damaged."
                ))
            throw EngineError.launchFailed("PAR1 roster names a PAR file of the set")
        }
    }

    /// The first other file of the set (same set hash) whose control hash and set hash both
    /// verify — the index first, then the lowest volume — for its roster. Index and volumes
    /// carry the identical file list.
    static func intactSibling(
        of anchor: URL, setHash: MD5Digest, in folder: URL
    ) -> (url: URL, archive: Par1Archive)? {
        let siblings =
            (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
        var best: (url: URL, archive: Par1Archive)?
        for url in siblings.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard url.lastPathComponent != anchor.lastPathComponent, isParArtifact(url),
                (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                let archive = try? Par1Parser.parse(fileURL: url),
                archive.setHash == setHash, archive.controlHashVerified, archive.setHashVerified
            else { continue }
            if best.map({ archive.volumeNumber < $0.archive.volumeNumber }) ?? true {
                best = (url, archive)
            }
        }
        return best
    }

    struct VolumeProbe {
        let volumeNumber: UInt64
        let dataOffset: UInt64
        let dataSize: UInt64
        let controlHashVerified: Bool
    }

    /// Header-level volume probe at O(chunk) memory: rejects on magic/version/set-hash
    /// BEFORE the control-hash pass, which streams MD5 over bytes 0x20..EOF in chunks. The
    /// declared data area must also fit the actual file — a lying header would otherwise
    /// surface as a mid-repair short read.
    static func probeVolume(at url: URL, expectedSetHash: MD5Digest) -> VolumeProbe? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let raw = try? handle.read(upToCount: Par1Parser.headerLength),
            raw.count == Par1Parser.headerLength
        else { return nil }
        let header = Data(raw)
        guard header.field(at: 0, count: 8) == Par1Parser.magic,
            header.leUInt32(at: 0x08) == Par1Parser.version1,
            let storedControl = header.field(at: 0x10, count: 16).flatMap(MD5Digest.init),
            let setHash = header.field(at: 0x20, count: 16).flatMap(MD5Digest.init),
            setHash == expectedSetHash,
            let volumeNumber = header.leUInt64(at: 0x30),
            let dataOffset = header.leUInt64(at: 0x50),
            let dataSize = header.leUInt64(at: 0x58)
        else { return nil }
        guard let actualSize = try? handle.seekToEnd(),
            dataOffset <= actualSize, dataSize <= actualSize - dataOffset
        else { return nil }

        var hasher = Insecure.MD5()
        hasher.update(data: header[header.index(header.startIndex, offsetBy: 0x20)...])
        guard (try? handle.seek(toOffset: UInt64(Par1Parser.headerLength))) != nil else {
            return nil
        }
        while let chunk = try? handle.read(upToCount: Par1Engine.chunkSize), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        let verified = MD5Digest(bytes: Data(hasher.finalize()))! == storedControl
        return VolumeProbe(
            volumeNumber: volumeNumber, dataOffset: dataOffset, dataSize: dataSize,
            controlHashVerified: verified)
    }

    /// `.par`, `.pNN`, `.qNN` — PAR1 artifacts never count as data-file rename candidates.
    static func isParArtifact(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext == "par" { return true }
        guard ext.count == 3, let first = ext.first, first == "p" || first == "q" else {
            return false
        }
        return ext.dropFirst().allSatisfy(\.isNumber)
    }
}

// MARK: - Per-file outcome

private struct Par1FileOutcome {
    enum State {
        case ok
        case missing
        case corrupt
        case renamed(from: String)

        var needsRecovery: Bool {
            switch self {
            case .missing, .corrupt: return true
            case .ok, .renamed: return false
            }
        }
        var isRenamed: Bool {
            if case .renamed = self { return true }
            return false
        }
    }

    let file: Par1FileEntry
    var state: State
}

// MARK: - Failure reasons

/// The plain reason a repair failed, for the log and the run's error.
enum Par1RepairFailure {
    static func reason(for error: Error) -> String {
        if let engine = error as? EngineError, case .engine(_, let message) = engine {
            return message
        }
        let nsError = error as NSError
        var posix = (nsError.userInfo[NSUnderlyingErrorKey] as? NSError)
            .flatMap { $0.domain == NSPOSIXErrorDomain ? Int32($0.code) : nil }
        if nsError.domain == NSPOSIXErrorDomain { posix = Int32(nsError.code) }
        switch (nsError.domain, nsError.code, posix) {
        case (_, _, ENOSPC?), (NSCocoaErrorDomain, NSFileWriteOutOfSpaceError, _):
            return "the disk is full"
        case (_, _, EDQUOT?):
            return "the disk quota is used up"
        case (_, _, EROFS?), (NSCocoaErrorDomain, NSFileWriteVolumeReadOnlyError, _):
            return "the disk is read-only"
        case (_, _, EACCES?), (_, _, EPERM?), (NSCocoaErrorDomain, NSFileWriteNoPermissionError, _):
            return "ModernPAR does not have permission to write in this folder"
        case (NSCocoaErrorDomain, NSFileReadNoPermissionError, _):
            return "ModernPAR does not have permission to read a file it needs"
        case (NSCocoaErrorDomain, NSFileNoSuchFileError, _),
            (NSCocoaErrorDomain, NSFileReadNoSuchFileError, _),
            (_, _, ENOENT?):
            return "a file it needs is no longer there"
        default:
            return nsError.localizedDescription
        }
    }
}

// MARK: - Recovered files

/// Writes a recovered file to a hidden temporary sibling, hashing as it goes. `seal()`
/// checks the roster MD5; `commit()` moves the file into place. An uncommitted writer leaves
/// nothing behind — a failed repair never deposits half a file under the real name.
private final class Par1RecoveryWriter {
    let finalURL: URL
    private let tempURL: URL
    private let size: UInt64
    private let expectedMD5: MD5Digest
    private let pool: Par1FilePool
    private var hasher = Insecure.MD5()
    private var written: UInt64 = 0
    private var committed = false

    init(finalURL: URL, size: UInt64, expectedMD5: MD5Digest, pool: Par1FilePool) throws {
        self.finalURL = finalURL
        self.tempURL = Par1RecoveryTemps.make(beside: finalURL)
        self.size = size
        self.expectedMD5 = expectedMD5
        self.pool = pool
        // Exclusive: never truncate something that already has this name.
        do {
            try Data().write(to: tempURL, options: .withoutOverwriting)
        } catch {
            Par1RecoveryTemps.release(tempURL)
            throw error
        }
    }

    /// Appends a recovered chunk, clipping the zero padding past the roster size.
    func append(_ chunk: [UInt8]) throws {
        guard written < size else { return }
        let take = Int(min(UInt64(chunk.count), size - written))
        let data = Data(chunk[0..<take])
        let offset = written
        try pool.withHandle(tempURL, mode: .write) { handle in
            try handle.seek(toOffset: offset)
            try handle.write(contentsOf: data)
        }
        hasher.update(data: data)
        written += UInt64(take)
    }

    /// True when every byte arrived, they hash to the roster MD5, and the file on disk —
    /// flushed, closed with any deferred error reported, then read back — holds exactly
    /// them. Throws when the disk reports an error.
    func seal(hooks: Par1TestHooks) throws -> Bool {
        let md5 = MD5Digest(bytes: Data(hasher.finalize()))
        guard written == size, md5 == expectedMD5 else { return false }
        hooks.beforeCheckingRebuild?(tempURL)
        try pool.finishWriting(tempURL)
        let onDisk = try par1DigestOnDisk(tempURL)
        return onDisk.size == size && onDisk.md5 == expectedMD5
    }

    /// Moves the sealed file to its roster name; the caller has moved any occupant aside.
    /// Never replaces: a name that is taken again fails the move instead.
    func commit() throws {
        try FileManager.default.moveItem(at: tempURL, to: finalURL)
        committed = true
        Par1RecoveryTemps.release(tempURL)
    }

    func discardIfUnfinished() {
        guard !committed else { return }
        try? FileManager.default.removeItem(at: tempURL)
        Par1RecoveryTemps.release(tempURL)
    }

    /// Keeps the sealed file under the visible name `name` beside its final location, for a
    /// commit that cannot place it; logs where it is. If even that move fails, the file stays
    /// under its hidden temporary name, and the log says so.
    func keep(as name: String, continuation: AsyncStream<EngineEvent>.Continuation) {
        committed = true
        let kept = finalURL.deletingLastPathComponent().appendingPathComponent(name)
        do {
            try FileManager.default.moveItem(at: tempURL, to: kept)
            Par1RecoveryTemps.release(tempURL)
            continuation.yield(
                .logLine(
                    "Kept the restored \"\(finalURL.lastPathComponent)\" as \"\(name)\"."))
        } catch {
            continuation.yield(
                .logLine(
                    "Kept the restored \"\(finalURL.lastPathComponent)\" as the hidden file \"\(tempURL.lastPathComponent)\"."
                ))
        }
    }
}

// MARK: - Cancellation

final class Par1CancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func checkCancelled() throws {
        if isCancelled { throw CancellationError() }
    }
}
