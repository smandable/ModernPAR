import Foundation
import ModernPARCore
import os

/// How an extractor moves something to the Trash: an existing output that Overwrite
/// replaces, and RAR volumes disposed of after a full extraction. The app uses `.system`;
/// tests pass one that moves into a temporary folder, so a test run never fills the real
/// Trash. The move answers where the item went when it can tell (nil when not), so an item
/// replaced for an output that then cannot be moved in can be put back.
public struct ExtractTrash: Sendable {
    private let move: @Sendable (URL) throws -> URL?

    public init(_ move: @escaping @Sendable (URL) throws -> URL?) {
        self.move = move
    }

    /// The user's Trash, through `FileManager.trashItem`.
    public static let system = ExtractTrash { url in
        var landed: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &landed)
        return landed as URL?
    }

    @discardableResult
    func callAsFunction(_ url: URL) throws -> URL? {
        try move(url)
    }
}

/// Staging + placement machinery shared by every extractor (RAR, zip): output is extracted
/// into a fresh hidden staging folder inside the destination, then moved into place — a
/// single top-level item lands directly (no enclosing folder); multiple items land in a
/// folder named after the archive. Staging means a cancelled or failed run never leaves
/// half-written output mixed into the user's folder, and "keep both" is a simple rename.
/// (ROADMAP Phase 4 "output placement"; Phase 5 reuses it for zip.)
public enum ExtractPlacement {

    public static let stagingPrefix = ".ModernPAR-extract-"

    /// Staging folders of runs still going in this process, by folder name (the name is
    /// unique per run, and unlike a path it does not depend on how the folder was reached:
    /// /var vs /private/var, a symlinked destination). The sweep never touches these: a
    /// long extraction's staging folder is older than the cutoff while it is still in use.
    private static let liveNames = OSAllocatedUnfairLock(initialState: Set<String>())

    static func isLive(_ staging: URL) -> Bool {
        liveNames.withLock { $0.contains(staging.lastPathComponent) }
    }

    /// Reclaims staging folders orphaned by a hard crash/power loss (the in-run cleanup is a
    /// `defer`, which cannot run if the process dies). Only sweeps clearly-stale ones so a
    /// hypothetical concurrent extraction from another ModernPAR process is not disturbed,
    /// and never one a run in this process is still using, however old.
    static func sweepStaleStaging(in folder: URL) {
        let manager = FileManager.default
        guard
            let entries = try? manager.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.creationDateKey], options: [])
        else { return }
        let cutoff = Date(timeIntervalSinceNow: -3600)
        for entry in entries where entry.lastPathComponent.hasPrefix(stagingPrefix) {
            let created =
                (try? entry.resourceValues(forKeys: [.creationDateKey]))?.creationDate
                ?? .distantPast
            if created < cutoff, !isLive(entry) { try? manager.removeItem(at: entry) }
        }
    }

    /// Creates the run's staging folder inside the destination (same volume → atomic move).
    static func makeStaging(in destFolder: URL) throws -> URL {
        let staging = destFolder.appendingPathComponent(
            stagingPrefix + UUID().uuidString.prefix(8), isDirectory: true)
        // Live before it exists, so no sweep can see it unprotected.
        _ = liveNames.withLock { $0.insert(staging.lastPathComponent) }
        do {
            try FileManager.default.createDirectory(
                at: staging, withIntermediateDirectories: false)
        } catch {
            // Not ours (it may already exist): only drop the protection.
            _ = liveNames.withLock { $0.remove(staging.lastPathComponent) }
            throw error
        }
        return staging
    }

    /// Removes the run's staging folder (whatever is left in it) and stops protecting it
    /// from the sweep. Every run that made one calls this on the way out.
    static func discardStaging(_ staging: URL) {
        if (try? FileManager.default.removeItem(at: staging)) == nil {
            // An archive can ask for folders nobody may open, which nothing can empty.
            settleModes(staging)
            try? FileManager.default.removeItem(at: staging)
        }
        _ = liveNames.withLock { $0.remove(staging.lastPathComponent) }
    }

    /// Settles the modes of everything under `url`: readable and writable by its owner, every
    /// folder openable, and no set-user-ID, set-group-ID or sticky bit. An archive can store
    /// a folder or file with no permissions at all, which would otherwise reach the user's
    /// folder locked, or leave a staging folder no one can remove; and a mode such as 4755
    /// would make an extracted program run as whoever owns it. Links are left alone (never
    /// followed).
    static func settleModes(_ url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return }
        func settle(adding owner: mode_t) {
            let wanted = (info.st_mode & 0o777) | owner
            if info.st_mode & 0o7777 != wanted { lchmod(url.path, wanted) }
        }
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            settle(adding: 0o700)
            let children =
                (try? FileManager.default.contentsOfDirectory(
                    at: url, includingPropertiesForKeys: nil, options: [])) ?? []
            for child in children { settleModes(child) }
        case S_IFREG:
            settle(adding: 0o600)
        default:
            break
        }
    }

    enum Placement {
        case placed(URL)
        /// Cancelled at the "already exists" prompt.
        case cancelledByUser
        /// Cancelled before the point of no return (`commit` refused).
        case cancelledBeforePlacing
        case nothingToPlace
        case failed(String)
    }

    /// Moves the staged output into the destination. Overwrite never replaces what the run
    /// reads from: `isReservedTarget` names the source archive and its sibling volumes, and
    /// any folder that holds one of `archiveVolumes` (the archive's own folder, or one above
    /// it) is reserved too. A colliding output is renamed instead. `commit` is the run's point
    /// of no return, asked after every prompt and before anything in `destFolder` changes:
    /// false = cancelled first.
    static func place(
        staging: URL,
        destFolder: URL,
        fallbackName: String,
        archiveVolumes: [URL],
        isReservedTarget: (URL) -> Bool,
        conflicts: ConflictBroker,
        trash: ExtractTrash,
        commit: () -> Bool,
        continuation: AsyncStream<EngineEvent>.Continuation
    ) -> Placement {
        let manager = FileManager.default
        settleModes(staging)
        let items: [URL]
        do {
            items = try manager.contentsOfDirectory(
                at: staging, includingPropertiesForKeys: nil, options: [])
        } catch {
            return .failed("Could not read the extraction output: \(error.localizedDescription)")
        }
        guard !items.isEmpty else { return .nothingToPlace }

        let source: URL
        var target: URL
        if items.count == 1 {
            source = items[0]
            target = destFolder.appendingPathComponent(items[0].lastPathComponent)
        } else {
            source = staging
            target = destFolder.appendingPathComponent(outputFolderName(fallbackName))
        }

        // Never let the conflict dialog put the SOURCE archive (a volume of its set, or the
        // folder it is in) in the Trash because an output name collides with it — rename.
        if isReservedTarget(target) || holdsArchive(target, volumes: archiveVolumes) {
            let safe = RARVolumes.uniqueDestination(for: target)
            continuation.yield(
                .logLine(
                    "Output name \(target.lastPathComponent) collides with the archive or its folder — extracting as \(safe.lastPathComponent)."
                ))
            target = safe
        }

        var replacesExisting = false
        if manager.fileExists(atPath: target.path) {
            switch conflicts.resolveSync(conflictAt: target) {
            case .overwrite, .overwriteAll:  // the broker normalizes; defensive here
                replacesExisting = true
            case .keepBoth:
                target = RARVolumes.uniqueDestination(for: target)
                continuation.yield(
                    .logLine("Keeping both — extracting as \(target.lastPathComponent)."))
            case .ask, .cancel:
                return .cancelledByUser
            }
        }

        // The point of no return: past every prompt, before the folder changes. A Cancel that
        // lands first wins and nothing is placed; once committed, the move completes and the
        // run ends as if no Cancel had been pressed.
        guard commit() else { return .cancelledBeforePlacing }

        // Where the item Overwrite replaces went, once it is in the Trash.
        var replaced: (url: URL?, name: String)?
        if replacesExisting {
            // Overwrite means "to the Trash", never "delete": where the Trash refuses the
            // item (a volume without one), it stays and the output is kept beside it.
            do {
                replaced = (try trash(target), target.lastPathComponent)
            } catch {
                let existing = target.lastPathComponent
                target = RARVolumes.uniqueDestination(for: target)
                continuation.yield(
                    .logLine(
                        "Could not move the existing \(existing) to the Trash, so it was left in place — extracting as \(target.lastPathComponent)."
                    ))
            }
        }

        do {
            try manager.moveItem(at: source, to: target)
        } catch {
            var message =
                "Could not move the extracted files into place: \(error.localizedDescription)"
            if let replaced {
                // The output is not coming: the item it was to replace goes back if it can.
                if let landed = replaced.url, (try? manager.moveItem(at: landed, to: target)) != nil
                {
                    message += " The existing \(replaced.name) was put back."
                } else {
                    message +=
                        " The existing \(replaced.name) is in the Trash"
                        + (replaced.url.map { " (\($0.path))" } ?? "") + "."
                }
            }
            return .failed(message)
        }
        if let replaced {
            continuation.yield(.logLine("Replaced existing \(replaced.name)."))
        }
        return .placed(target)
    }

    /// The name of the folder a multi-item output goes in: the archive's base name, unless
    /// that cannot name a folder of its own — empty, only dots (an archive called
    /// `..part1.rar` or `...zip` would otherwise name the destination or the folder above
    /// it), a path, or the staging prefix.
    static func outputFolderName(_ base: String) -> String {
        let usable =
            !base.isEmpty && !base.allSatisfy { $0 == "." } && !base.contains("/")
            && !base.hasPrefix(stagingPrefix)
        return usable ? base : "Extracted Files"
    }

    /// Whether replacing `target` would take one of `volumes` with it: `target` is a volume, or
    /// the folder a volume is in, or a folder above that. Paths are compared fully resolved
    /// (symlinks, `/var` vs `/private/var`) and without regard to letter case or Unicode form,
    /// so a case-sensitive volume at worst renames an output it did not have to.
    static func holdsArchive(_ target: URL, volumes: [URL]) -> Bool {
        guard let resolvedTarget = resolvedComponents(target) else { return false }
        for volume in volumes {
            guard let resolvedVolume = resolvedComponents(volume) else { continue }
            if resolvedVolume.count >= resolvedTarget.count,
                Array(resolvedVolume.prefix(resolvedTarget.count)) == resolvedTarget
            {
                return true
            }
        }
        return false
    }

    /// `url`'s path through POSIX `realpath` (nil when nothing is there), split into
    /// components folded the way the disk compares names.
    private static func resolvedComponents(_ url: URL) -> [String]? {
        guard let resolved = realpath(url.path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved).split(separator: "/").map {
            $0.folding(options: .caseInsensitive, locale: nil)
        }
    }
}

/// Logs an engine failure's message (if any) and finishes the stream with it.
func yieldExtractFailure(
    _ error: EngineError, continuation: AsyncStream<EngineEvent>.Continuation
) {
    if case .engine(_, let message) = error {
        continuation.yield(.logLine(message))
    }
    continuation.yield(.finished(.failure(error)))
}
