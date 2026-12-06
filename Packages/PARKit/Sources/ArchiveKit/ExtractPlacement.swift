import Foundation
import ModernPARCore
import os

/// How an extractor moves something to the Trash: an existing output that Overwrite
/// replaces, and RAR volumes disposed of after a full extraction. The app uses `.system`;
/// tests pass one that moves into a temporary folder, so a test run never fills the real
/// Trash.
public struct ExtractTrash: Sendable {
    private let move: @Sendable (URL) throws -> Void

    public init(_ move: @escaping @Sendable (URL) throws -> Void) {
        self.move = move
    }

    /// The user's Trash, through `FileManager.trashItem`.
    public static let system = ExtractTrash { url in
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    func callAsFunction(_ url: URL) throws {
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
        try? FileManager.default.removeItem(at: staging)
        _ = liveNames.withLock { $0.remove(staging.lastPathComponent) }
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

    /// Moves the staged output into the destination. `isReservedTarget` names items that must
    /// NEVER be trashed by the overwrite policy (the source archive and its sibling volumes) —
    /// a colliding output is renamed instead. `commit` is the run's point of no return, asked
    /// after every prompt and before anything in `destFolder` changes: false = cancelled first.
    static func place(
        staging: URL,
        destFolder: URL,
        fallbackName: String,
        isReservedTarget: (URL) -> Bool,
        conflicts: ConflictBroker,
        trash: ExtractTrash,
        commit: () -> Bool,
        continuation: AsyncStream<EngineEvent>.Continuation
    ) -> Placement {
        let manager = FileManager.default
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
            target = destFolder.appendingPathComponent(fallbackName)
        }

        // Never let the conflict dialog put the SOURCE archive (or a sibling volume of its
        // set) in the Trash because an output name collides with it — rename instead.
        if isReservedTarget(target) {
            let safe = RARVolumes.uniqueDestination(for: target)
            continuation.yield(
                .logLine(
                    "Output name \(target.lastPathComponent) collides with the archive — extracting as \(safe.lastPathComponent)."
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

        if replacesExisting {
            do {
                try trashOrRemove(target, trash: trash)
            } catch {
                return .failed(
                    "Could not replace \(target.lastPathComponent): \(error.localizedDescription)")
            }
            continuation.yield(.logLine("Replaced existing \(target.lastPathComponent)."))
        }

        do {
            try manager.moveItem(at: source, to: target)
        } catch {
            return .failed(
                "Could not move the extracted files into place: \(error.localizedDescription)")
        }
        return .placed(target)
    }

    /// Prefer the Trash (recoverable) for "overwrite"; fall back to deletion where the Trash
    /// is unavailable (some network volumes).
    private static func trashOrRemove(_ url: URL, trash: ExtractTrash) throws {
        do {
            try trash(url)
        } catch {
            try FileManager.default.removeItem(at: url)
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
