import CUnrar
import Foundation
import ModernPARCore

/// Set by the stream's `onTermination` (or the session's Cancel, through the shared gate),
/// polled by the shim's `should_cancel` callback on engine threads (same shape as Par2Kit's
/// token; duplicated so the modules stay independent).
final class ExtractCancelToken: @unchecked Sendable {
    /// The run's point of no return; the session holds the same object when it passed one in
    /// `ExtractOptions.commitGate`, so its Cancel and the extractor's commit are one decision.
    let gate: ExtractCommitGate

    init(gate: ExtractCommitGate? = nil) {
        self.gate = gate ?? ExtractCommitGate()
    }

    /// No effect once the run committed to placing its output.
    func cancel() {
        gate.cancel()
    }

    var isCancelled: Bool { gate.isCancelled }

    /// The point of no return (see `ExtractCommitGate.commit()`).
    func commit() -> Bool { gate.commit() }
}

/// Bridges the engine's synchronous password callback (blocking an engine-queue thread, never
/// the main thread) to the async `PasswordProvider`, caching the first answer so a
/// list-pass + extract-pass operation prompts the user exactly once. (ROADMAP Phase 4)
final class PasswordBroker: @unchecked Sendable {
    private let lock = NSLock()
    private let provider: any PasswordProvider
    private let token: ExtractCancelToken
    private let archiveName: String
    private var cached: String?
    private var prompts = 0

    init(provider: any PasswordProvider, token: ExtractCancelToken, archiveName: String) {
        self.provider = provider
        self.token = token
        self.archiveName = archiveName
    }

    /// How many times the async provider was actually consulted (the prompt-once contract).
    var promptCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return prompts
    }

    /// True once any password request happened — used to tell "wrong password" from "corrupt
    /// data" on formats that cannot distinguish them (RAR3 has no password check value).
    var wasConsulted: Bool { promptCount > 0 }

    /// Blocking bridge for the C callback. Returns nil when the user declines or the run is
    /// cancelled while the prompt is up.
    func passwordSync() -> String? {
        if token.isCancelled { return nil }  // never raise a prompt for a dead run
        lock.lock()
        if let cached {
            lock.unlock()
            return cached
        }
        prompts += 1
        lock.unlock()

        let semaphore = DispatchSemaphore(value: 0)
        let box = ValueBox<String?>(nil)
        let provider = provider
        let name = archiveName
        Task.detached {
            box.set(await provider.password(forVolume: name))
            semaphore.signal()
        }
        // Poll so a cancelled run never leaves the engine thread waiting on UI forever.
        while semaphore.wait(timeout: .now() + .milliseconds(100)) == .timedOut {
            if token.isCancelled { return nil }
        }
        guard let value = box.get(), !value.isEmpty else { return nil }
        lock.lock()
        cached = value
        lock.unlock()
        return value
    }
}

/// Same blocking-bridge shape for the destination-conflict decision.
final class ConflictBroker: @unchecked Sendable {
    private let resolver: any ConflictResolver
    private let token: ExtractCancelToken
    /// "Overwrite All" answers every later conflict in THIS run without another dialog
    /// (the original's overwrite-all option; ROADMAP Phase 8 polish).
    private let rememberedOverwrite = ValueBox<Bool>(false)

    init(resolver: any ConflictResolver, token: ExtractCancelToken) {
        self.resolver = resolver
        self.token = token
    }

    func resolveSync(conflictAt url: URL) -> ConflictPolicy {
        if rememberedOverwrite.get() { return .overwrite }
        if token.isCancelled { return .cancel }  // never raise a dialog for a dead run
        let semaphore = DispatchSemaphore(value: 0)
        let box = ValueBox<ConflictPolicy>(.cancel)
        let resolver = resolver
        Task.detached {
            box.set(await resolver.resolve(conflictAt: url))
            semaphore.signal()
        }
        while semaphore.wait(timeout: .now() + .milliseconds(100)) == .timedOut {
            if token.isCancelled { return .cancel }
        }
        let decision = box.get()
        if decision == .overwriteAll {
            rememberedOverwrite.set(true)
            return .overwrite
        }
        // `.ask` is an input policy, not a decision — treat it as a refusal.
        return decision == .ask ? .cancel : decision
    }
}

/// Lock-protected single value handed across the sync/async boundary.
final class ValueBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func set(_ newValue: Value) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// One archive entry from the list pass.
struct RAREntry: Sendable {
    var name: String
    var unpackedSize: UInt64
    var isDirectory: Bool
    var isEncrypted: Bool
    /// Format generation needed to unpack (15/20/29 for RAR1.5–4.x, 50+ for RAR5).
    var unpVersion: Int
    /// Raw on-disk name bytes for legacy (pre-RAR5) headers that carried NO Unicode name —
    /// nil for RAR5 and unicode-flagged entries, whose `name` is authoritative. When these
    /// bytes are not valid UTF-8, `name` is the engine's truncated-at-first-bad-byte reading
    /// (often empty) and `LegacyFilenameDecoder` plans a decoded redirect. (ROADMAP Phase 7)
    var rawNameBytes: [UInt8]? = nil
    /// Links: the shim's UNRARSHIM_REDIRECT_* kind (0 for a plain entry), and what the link
    /// names when the header says so whole (nil for RAR 1.5–4.x symlinks).
    var redirectKind: Int32 = 0
    var redirectTarget: String? = nil
    /// The header gives the link a target that cannot be passed on whole (too long, or not
    /// reading back as the stored bytes): UnRAR may link somewhere else than any name the
    /// plan could check.
    var redirectTargetCut = false
}

/// Collects the list pass results (entry callback) and abort facts. Engine callbacks arrive
/// synchronously on the calling thread for listing, but stay lock-protected for uniformity.
final class ListCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [RAREntry] = []
    private var missingVolumeName: String?
    let broker: PasswordBroker
    let token: ExtractCancelToken

    init(broker: PasswordBroker, token: ExtractCancelToken) {
        self.broker = broker
        self.token = token
    }

    func add(_ entry: RAREntry) {
        lock.lock()
        entries.append(entry)
        lock.unlock()
    }

    func noteMissingVolume(_ name: String) {
        lock.lock()
        missingVolumeName = name
        lock.unlock()
    }

    var collected: [RAREntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    var missingVolume: String? {
        lock.lock()
        defer { lock.unlock() }
        return missingVolumeName
    }
}

/// Row identity for the RAR extract pass, keyed by archive-order entry index (the shim's
/// `entry_index`) — names cannot key legacy archives, where mangled names collide or are
/// empty. The name carried here is the DISPLAY name (decoded when a decode plan applies).
struct ExtractRowRef: Sendable {
    let id: UUID
    let name: String
}

/// Serializes extraction callbacks (engine threads) into `EngineEvent`s on the continuation,
/// accumulating progress and the per-file outcome tallies the result mapping needs.
final class ExtractBridge: @unchecked Sendable {
    private let lock = NSLock()
    private let continuation: AsyncStream<EngineEvent>.Continuation
    private let idsByName: [String: UUID]
    /// RAR only: file rows by entry index, and the per-entry destination redirects (absolute
    /// staging paths) the shim's `destination_override` callback serves. Empty for zip.
    private let rowsByIndex: [Int: ExtractRowRef]
    private let overridePathsByIndex: [Int: String]
    /// RAR only: log lines to write when an entry starts (renames it is the first to need).
    private let notesByIndex: [Int: [String]]
    /// RAR only: entries withheld from the engine (nothing is written for them), with the
    /// reason the log gives, and folder entries with no place of their own (the destination
    /// itself), which are withheld without counting as undelivered.
    private var withheldReasons: [Int: String]
    private let placelessFolders: Set<Int>
    /// Encrypted entries in pre-RAR5 formats only — RAR5 verifies passwords up front (check
    /// value), so only legacy formats can masquerade a wrong password as a CRC failure.
    private let legacyEncryptedNames: Set<String>
    private let legacyEncryptedIndices: Set<Int>
    private let totalBytes: UInt64
    private var doneBytes: UInt64 = 0
    private var lastPermille = -1
    private var succeededCount = 0
    private var failedCount = 0
    private var skippedCount = 0
    /// Failures of an entry's data (not of creating its file), and whether every one of them
    /// was a pre-RAR5 encrypted entry: the wrong-password signature.
    private var dataFailedCount = 0
    private var allDataFailuresWereLegacyEncrypted = true
    private var missingVolumeName: String?
    private var visitedVolumePaths: [String] = []
    /// Rows shown as extracting whose entry has not ended yet (started, not done or skipped).
    private var openRows: Set<UUID> = []
    /// Rows shown as extracted. They only reach the user's folder if the run places its
    /// staging output; see `withdrawUndelivered()`.
    private var extractedRows: Set<UUID> = []
    /// RAR only: entries (by index) the engine reported written, folders included.
    private var delivered: Set<Int> = []

    let broker: PasswordBroker
    let token: ExtractCancelToken

    init(
        continuation: AsyncStream<EngineEvent>.Continuation,
        idsByName: [String: UUID],
        legacyEncryptedNames: Set<String>,
        totalBytes: UInt64,
        broker: PasswordBroker,
        token: ExtractCancelToken,
        rowsByIndex: [Int: ExtractRowRef] = [:],
        legacyEncryptedIndices: Set<Int> = [],
        overridePathsByIndex: [Int: String] = [:],
        notesByIndex: [Int: [String]] = [:],
        withheldReasons: [Int: String] = [:],
        placelessFolders: Set<Int> = []
    ) {
        self.continuation = continuation
        self.idsByName = idsByName
        self.legacyEncryptedNames = legacyEncryptedNames
        self.totalBytes = totalBytes
        self.broker = broker
        self.token = token
        self.rowsByIndex = rowsByIndex
        self.legacyEncryptedIndices = legacyEncryptedIndices
        self.overridePathsByIndex = overridePathsByIndex
        self.notesByIndex = notesByIndex
        self.withheldReasons = withheldReasons
        self.placelessFolders = placelessFolders
    }

    /// Index-first row lookup (RAR); zip passes no index and keys by name.
    private func row(index: Int?, name: String) -> (id: UUID, displayName: String)? {
        if let index, let ref = rowsByIndex[index] { return (ref.id, ref.name) }
        if let id = idsByName[name] { return (id, name) }
        return nil
    }

    /// The absolute path this entry is written to, served to the shim's
    /// `destination_override` callback; nil withholds the entry.
    func overridePath(forEntry index: Int) -> String? {
        overridePathsByIndex[index]
    }

    /// Withholds an entry while the engine runs (its planned place could not be handed over),
    /// with the reason the log gives once the engine reports it.
    func withhold(_ index: Int, reason: String) {
        lock.lock()
        withheldReasons[index] = reason
        lock.unlock()
    }

    func fileStart(_ name: String, index: Int? = nil) {
        for note in index.flatMap({ notesByIndex[$0] }) ?? [] { continuation.yield(.logLine(note)) }
        if let row = row(index: index, name: name) {
            lock.lock()
            openRows.insert(row.id)
            lock.unlock()
            continuation.yield(.fileStatusChanged(id: row.id, status: .checking))
        }
    }

    /// Ends every row still shown as extracting once the extract pass has returned: an entry
    /// the engine started but never finished (a wrong password, a fatal error, a cancel).
    /// `stoppedByUser` (a cancel, or a declined password prompt) leaves them "not extracted
    /// yet"; anything else is a failure, so they read "could not be extracted".
    func endOpenEntries(stoppedByUser: Bool) {
        lock.lock()
        let rows = openRows
        openRows.removeAll()
        lock.unlock()
        let status: FileStatus = stoppedByUser ? .pending : .unrecoverableCorrupt
        for id in rows { continuation.yield(.fileStatusChanged(id: id, status: status)) }
    }

    /// The run ends without placing its output: the staging folder (and everything unpacked
    /// into it, broken files kept by "Keep incorrectly expanded files" included) is removed,
    /// so nothing reached the user's folder. Rows shown as extracted go back to "not
    /// extracted yet"; rows that failed or were skipped keep saying so. Call before the
    /// run's final `.finished`, after `endOpenEntries`.
    func withdrawUndelivered() {
        lock.lock()
        let rows = extractedRows
        extractedRows.removeAll()
        lock.unlock()
        for id in rows { continuation.yield(.fileStatusChanged(id: id, status: .pending)) }
        continuation.yield(.logLine("Nothing was extracted."))
    }

    /// Raw diagnostic line into the par-output pane (engine error details).
    func note(_ line: String) {
        continuation.yield(.logLine(line))
    }

    /// A warning-class skip (refused symlink, duplicate name, unwritable entry): reported and
    /// counted as skipped — NOT a data failure, so it never reads as "the archive is damaged"
    /// nor feeds the wrong-password heuristic.
    func skip(_ name: String, reason: String, index: Int? = nil) {
        lock.lock()
        skippedCount += 1
        lock.unlock()
        if let id = row(index: index, name: name)?.id {
            lock.lock()
            openRows.remove(id)
            lock.unlock()
            continuation.yield(.fileStatusChanged(id: id, status: .notInSet))
        }
        continuation.yield(.logLine("Skipped \"\(name)\" (\(reason))."))
    }

    /// An entry with no usable name (not valid Unicode): there is no row to look up — a
    /// name made up for it could be a real file's — so it is only counted and reported.
    func skipUnnamed(position: Int, reason: String) {
        lock.lock()
        skippedCount += 1
        lock.unlock()
        continuation.yield(
            .logLine("Skipped an entry with no usable name (entry \(position), \(reason))."))
    }

    /// Engine code 21 (UNRARSHIM_UNKNOWN_ERROR) on a per-file basis means the entry was
    /// SKIPPED with a warning (e.g. an unsafe/absolute symlink the engine never extracts) —
    /// reported, but it must not read as data damage.
    func fileDone(_ name: String, code: Int32, index: Int? = nil) {
        let legacyEncrypted =
            index.map { legacyEncryptedIndices.contains($0) } ?? legacyEncryptedNames.contains(name)
        let row = row(index: index, name: name)
        if code == Int32(UNRARSHIM_WITHHELD.rawValue) {
            withheldDone(name, index: index, row: row)
            return
        }
        lock.lock()
        if code == 0 {
            if let index { delivered.insert(index) }
            // RAR reports its folder entries too; they have no row and are not files.
            if row != nil || index == nil { succeededCount += 1 }
        } else if code == Int32(UNRARSHIM_UNKNOWN_ERROR.rawValue) {
            skippedCount += 1
        } else {
            failedCount += 1
            // A file that could not be created says nothing about the password, either way.
            if code != Int32(UNRARSHIM_CREATE_ERROR.rawValue) {
                dataFailedCount += 1
                if !legacyEncrypted { allDataFailuresWereLegacyEncrypted = false }
            }
        }
        if let row { openRows.remove(row.id) }
        lock.unlock()
        guard let row else { return }
        if code == 0 {
            lock.lock()
            extractedRows.insert(row.id)
            lock.unlock()
            continuation.yield(.fileStatusChanged(id: row.id, status: .ok))
        } else if code == Int32(UNRARSHIM_UNKNOWN_ERROR.rawValue) {
            continuation.yield(.fileStatusChanged(id: row.id, status: .notInSet))
            continuation.yield(
                .logLine("Skipped \"\(row.displayName)\" (link or unsupported entry)."))
        } else {
            continuation.yield(.fileStatusChanged(id: row.id, status: .unrecoverableCorrupt))
            continuation.yield(
                .logLine(
                    code == Int32(UNRARSHIM_CREATE_ERROR.rawValue)
                        ? "Could not create \"\(row.displayName)\" in the destination (its name may be too long or not allowed on this disk)."
                        : "Failed to extract \"\(row.displayName)\" (code \(code))."))
        }
    }

    /// RAR only: entries (by index) the engine reported written.
    var deliveredEntries: Set<Int> {
        lock.lock()
        defer { lock.unlock() }
        return delivered
    }

    /// An entry that was written but may not stay (it was removed from staging before
    /// anything was placed): it reads as skipped, not extracted.
    func revoke(_ index: Int, reason: String) {
        let row = row(index: index, name: "")
        lock.lock()
        guard delivered.remove(index) != nil else {
            lock.unlock()
            return
        }
        skippedCount += 1
        if let row {
            succeededCount -= 1
            extractedRows.remove(row.id)
        }
        lock.unlock()
        if let row {
            continuation.yield(.fileStatusChanged(id: row.id, status: .notInSet))
            continuation.yield(.logLine("Skipped \"\(row.displayName)\" (\(reason))."))
        }
    }

    /// An entry the engine was told not to write: counted as skipped (not delivered, so the
    /// archive is kept) unless it is a folder entry naming the destination itself.
    private func withheldDone(_ name: String, index: Int?, row: (id: UUID, displayName: String)?) {
        lock.lock()
        if let row { openRows.remove(row.id) }
        let reason = index.flatMap { withheldReasons[$0] }
        let silent = index.map { placelessFolders.contains($0) } ?? false
        if !silent { skippedCount += 1 }
        lock.unlock()
        guard !silent else { return }
        if let row { continuation.yield(.fileStatusChanged(id: row.id, status: .notInSet)) }
        continuation.yield(
            .logLine(
                "Skipped \"\(row?.displayName ?? name)\" (\(reason ?? "it was not in the archive's listing"))."
            ))
    }

    func addBytes(_ bytes: UInt64) {
        // The yield happens INSIDE the lock so concurrent engine threads cannot reorder
        // progress fractions (the continuation yield is cheap and non-reentrant).
        lock.lock()
        defer { lock.unlock() }
        let (sum, overflow) = doneBytes.addingReportingOverflow(bytes)
        doneBytes = overflow ? .max : sum
        let fraction =
            totalBytes > 0 ? min(1, Double(doneBytes) / Double(totalBytes)) : 0
        let permille = Int(fraction * 1000)
        // The engine reports every unpacked chunk; rate-limit to 0.1% steps so a multi-GB
        // archive does not flood the main actor with progress events.
        guard permille != lastPermille else { return }
        lastPermille = permille
        continuation.yield(.overallProgress(fraction: fraction))
    }

    func volumeChanged(_ name: String) {
        // Remembered for segment disposal: only volumes the engine actually visited (plus
        // the opened first volume) may ever be trashed/deleted. (ROADMAP Phase 7)
        lock.lock()
        visitedVolumePaths.append(name)
        lock.unlock()
        continuation.yield(
            .logLine("Continuing in volume \((name as NSString).lastPathComponent)."))
    }

    /// Full paths of every volume the engine switched to during the extract pass.
    var visitedVolumes: [String] {
        lock.lock()
        defer { lock.unlock() }
        return visitedVolumePaths
    }

    func noteMissingVolume(_ name: String) {
        lock.lock()
        missingVolumeName = name
        lock.unlock()
    }

    var missingVolume: String? {
        lock.lock()
        defer { lock.unlock() }
        return missingVolumeName
    }

    var succeeded: Int {
        lock.lock()
        defer { lock.unlock() }
        return succeededCount
    }

    var failed: Int {
        lock.lock()
        defer { lock.unlock() }
        return failedCount
    }

    var skipped: Int {
        lock.lock()
        defer { lock.unlock() }
        return skippedCount
    }

    /// True when every failure of an entry's data was a pre-RAR5 encrypted entry — combined
    /// with "a password was asked for", that is the legacy wrong-password signature (RAR2/3
    /// have no password check value, so a wrong key only ever surfaces as a CRC failure).
    /// Files that could not be created are left out: they neither show nor rule out a wrong
    /// password.
    var failuresLookLikeWrongPassword: Bool {
        lock.lock()
        defer { lock.unlock() }
        return dataFailedCount > 0 && allDataFailuresWereLegacyEncrypted
    }
}
