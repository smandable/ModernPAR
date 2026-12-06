import Foundation
import Observation

/// Per-window, observable session driving one verify/repair/create/extract operation.
///
/// It consumes the engine's `AsyncStream<EngineEvent>` and folds events into the model
/// (@Observable coalesces SwiftUI invalidation per runloop turn). Cancellation cancels the
/// consuming `Task`, whose termination stops the engine cooperatively (reproduces Cmd-.).
/// (ARCHITECTURE.md §4.2)
@MainActor
@Observable
public final class OperationSession {
    public private(set) var rows: [FileEntry] = []
    /// The rows' total size, summed when the roster arrives rather than on every redraw: a
    /// status change per row must not cost a pass over 100,000 rows.
    public private(set) var rosterBytes: UInt64 = 0
    public private(set) var docStatus: DocStatus = .waitingToStart
    public private(set) var progress: Double = 0
    public private(set) var log: [String] = []
    public private(set) var isBusy = false
    /// The parsed set powering the header line — produced by the native read-only parser the
    /// moment a set is opened, before any engine runs. (ARCHITECTURE.md §1.3)
    public private(set) var parSet: ParSet?
    /// Non-nil when the open set was written by ModernPAR 1.0.1 or earlier with an empty
    /// member, so its stored checksums are shifted. The window explains it and offers no
    /// repair; `startVerify` refuses one whatever the caller asks for.
    public var emptyFileDefect: Par2EmptyFileDefect? { parSet?.emptyFileDefect }
    /// Set when the opened document is a checksum file (`.sfv`, `.md5`) rather than a PAR
    /// set — even when it turned out unusable, so the window keeps its checksum wording.
    /// Such a window verifies only: `parSet` stays nil, so nothing here can repair, and
    /// `AutoDeletePnn` never sweeps the checksum file.
    public private(set) var checksumFormat: ChecksumFormat?
    /// The parsed checksum file powering the header, when it was usable.
    public private(set) var checksumList: ChecksumList?
    /// Set when the checksum file was opened through a symlink: the path the user opened.
    /// `anchorURL` is the file the link points to, and its folder is the one checked.
    public private(set) var checksumOpenedLink: String?

    /// The log line for a checksum file opened through a link, nil otherwise.
    private var checksumLinkNote: String? {
        guard let checksumOpenedLink, let anchorURL else { return nil }
        let name = (checksumOpenedLink as NSString).lastPathComponent
        return
            "“\(name)” is a link to \(anchorURL.path): the files beside that file are the ones checked."
    }
    /// Set when an auto-verify wants to run but engine I/O needs a folder grant the session
    /// doesn't have — the UI presents the one-time powerbox panel and calls
    /// `folderGrantResolved`/`folderGrantDeclined`. (ROADMAP Phase 3)
    public private(set) var awaitingFolderGrant = false
    /// What to run once the folder grant resolves — verify (the Phase 3 flow) or extract
    /// (Phase 4; extraction writes its output into the granted folder).
    private enum PendingGrantAction {
        case verify(autoRepair: Bool, verifyOnly: Bool)
        case extract(
            extractor: any ArchiveExtractor,
            options: ExtractOptions,
            password: any PasswordProvider,
            conflicts: any ConflictResolver,
            preservingHistory: Bool)
    }
    private var pendingGrantAction: PendingGrantAction?
    /// The verify a declined folder grant set aside, kept so the banner's Grant Folder Access…
    /// runs that same verify once access is given: a Verify Only must not come back as a
    /// Verify that repairs and post-processes. Cleared when anything else runs or opens.
    private var declinedVerify: (autoRepair: Bool, verifyOnly: Bool)?
    /// What the user opened (file or folder) and the `.par2`/`.par` it anchored to — kept so
    /// Verify can hand the engine a route with fresh security-scoped bookmarks.
    public private(set) var openedURL: URL?
    public private(set) var anchorURL: URL?
    /// The other PAR sets a folder-open found besides the one this window took (v1.3), one
    /// file per set, nearest first. Published only when the open asked for them
    /// (`reportsOtherSets`); the window opens each in its own window, asking first when there
    /// are many. `otherSetsFound` bumps each time a new list is published.
    public private(set) var otherSets: [URL] = []
    public private(set) var otherSetsFound = 0
    /// When a folder was opened: the path, relative to that folder, of the set or checksum file
    /// this window took from it (`sub/set.par2`). The window keeps it with its restored state,
    /// so a window restored at the next launch shows the same set (`reopen`). Nil otherwise.
    public private(set) var openedSetPath: String?
    /// Where extraction placed its output (ROADMAP Phase 4) — powers "Show in Finder".
    public private(set) var placedURL: URL?
    /// Whether the anchor is an archive (.rar/.zip/.7z/.001/SFX) — resolved ONCE when the anchor
    /// is set. The `.001`/`.exe` forms sniff file bytes, and the toolbar/menus read this on
    /// every render — they must never do file I/O in the view body. (Phase 8 review)
    public private(set) var anchorIsArchive = false
    /// The terminal error of the last run, if it failed — the UI reacts to extraction's
    /// `.badPassword` / `.passwordNeeded` by re-prompting and re-running.
    public private(set) var lastError: EngineError?
    /// Why the last extraction failed, in the extractor's own words ("This 7z archive is
    /// encrypted…"), for the status area. Nil after any other run, and while one runs.
    public private(set) var failureReason: String?
    /// Bumped each time a VERIFY/REPAIR run ends in a green state — the post-processing
    /// trigger (ROADMAP Phase 5). Extraction runs never bump it, so a chained extraction's
    /// own green end state cannot re-fire the chain.
    public private(set) var postProcessReady = 0
    /// Bumped whenever the session reaches a point where no further work will START ITSELF:
    /// a run finished, an open parsed without chaining a verify, a folder grant was declined,
    /// or a busy run was cancelled. The one-by-one multi-open queue settles on this — after a
    /// runloop tick, so a chain/retry fired by the same event has already re-marked the
    /// session busy. (doc-01 §5.6 `SimultaneousProcessing`; ROADMAP Phase 7)
    public private(set) var runEnded = 0
    /// How the last engine run ended — recorded in the same job that bumps `runEnded` for a
    /// finished run, or by `cancel()`. The "operation finished" notification decides from
    /// it (`CompletionNotices`); parse-only opens and declined grants record nothing.
    public private(set) var lastRunEnd: RunEnd?
    private var runEndSequence = 0
    /// `AutoDeletePnn` (doc-01 §5.1), mirrored from Settings by the window. When on, the set's
    /// par files go to the Trash once they have done their job: after a successful RESTORE,
    /// or after an extraction run from the set's window (the automatic post-process chain,
    /// Run Post-Processing, or the Extract button that follows it) succeeds. A clean verify alone
    /// never sweeps — a set kept for safekeeping must stay intact. See `parFilesAreDone`.
    public var trashesParFilesWhenDone = false
    /// Set once this document's par files were swept (or the sweep was attempted), so a
    /// restore followed by a chained extraction only ever trashes once. Cleared when a
    /// different document is opened.
    public private(set) var parFilesSwept = false
    /// Whether this document's LAST verify/repair run ended green (all OK or restored, with
    /// or without renames). Cleared when a verify starts, so a cancelled, failed or
    /// still-damaged verify — or none at all — never counts. An extraction may only sweep
    /// the set's par files when this holds: a set that still needs its recovery data (say
    /// `a.zip` OK but `b.mkv` damaged, then Run Post-Processing on `a.zip`) must keep it.
    public private(set) var lastVerifyEndedGreen = false
    /// Whether the last extraction run delivered its whole payload
    /// (`OperationSummary.payloadFullyDelivered`). A run can end `.extractedSuccessfully`
    /// with entries skipped; its volumes are kept, and so must be the PAR set protecting them.
    public private(set) var lastExtractionFullyDelivered = false
    /// The folder grant the last engine run used. A chained extraction replaces `openedURL`
    /// with the archive, so a set opened as a dropped FOLDER would otherwise have no scope
    /// left to trash its par files in.
    private var lastRunFolderBookmark: Data?

    /// Which kind of operation the current/last run was — post-processing only chains off
    /// verify/repair, and the UI's archive affordances key off extraction.
    private enum RunKind { case verifyRepair, extract, create }
    private var runKind: RunKind = .verifyRepair
    /// The running verify is Operation ▸ Verify Only: the deliberate check with no side
    /// effects, so a green end does not arm the post-process chain (which extracts and can
    /// move volumes to the Trash).
    private var runIsVerifyOnly = false

    /// What the file list holds: an archive's entries once the window opened or chained into
    /// an archive (the extractors list entries with their own status meanings), the files a
    /// checksum file lists, otherwise the recovery set's files.
    public var fileListKind: FileListKind {
        if anchorIsArchive || runKind == .extract { return .archive }
        return checksumFormat != nil ? .checksumList : .recoverySet
    }

    /// Fast id → index map kept in sync with `rows` so batch application stays O(events), not O(n²).
    private var indexByID: [UUID: Int] = [:]

    /// Finder-style name sort for the file table (the original's `.sit.2` < `.sit.10`):
    /// case-insensitive with digit runs compared numerically. Hand-rolled over precomputed
    /// lowercased scalar keys — `localizedStandardCompare` costs seconds at the 32 768-row
    /// PAR2 scale (locale machinery per comparison) and broke the scale budget.
    nonisolated static func displaySorted(_ files: [FileEntry]) -> [FileEntry] {
        let keyed = files.map { (entry: $0, key: SortKey($0.name)) }
        return keyed.sorted { numericAwareLess($0.key, $1.key) }.map(\.entry)
    }

    /// Precomputed per-name sort key. Digit classification happens HERE, once per scalar —
    /// `UnicodeScalar.properties` is ICU-backed and far too slow for the comparator's hot
    /// loop at the 32k scale (the ASCII fast path keeps typical rosters ICU-free entirely).
    nonisolated struct SortKey {
        let scalars: [UnicodeScalar]
        let digit: [Bool]

        init(_ name: String) {
            let lowered = Array(name.lowercased().unicodeScalars)
            scalars = lowered
            digit = lowered.map { scalar in
                if scalar.value < 128 { return scalar.value >= 48 && scalar.value <= 57 }
                return scalar.properties.numericType == .decimal
            }
        }
    }

    /// Lexicographic over a TOKEN stream: a digit run is one token ordered by (magnitude,
    /// digits, padding); any digit token sorts before any non-digit scalar. Classifying
    /// digit-vs-non-digit FIRST (never by raw scalar value) is what makes this a strict
    /// weak ordering — fullwidth digits (U+FF10…) have scalar values above ASCII letters
    /// and the mixed rule produced sort cycles. (Phase 8 review)
    nonisolated static func numericAwareLess(_ ka: SortKey, _ kb: SortKey) -> Bool {
        let a = ka.scalars
        let b = kb.scalars
        var i = 0
        var j = 0
        while i < a.count, j < b.count {
            let aDigit = ka.digit[i]
            let bDigit = kb.digit[j]
            if aDigit != bDigit { return aDigit }
            if aDigit {
                var ea = i
                var eb = j
                while ea < a.count, ka.digit[ea] { ea += 1 }
                while eb < b.count, kb.digit[eb] { eb += 1 }
                var ia = i
                var jb = j
                while ia < ea, a[ia] == "0" { ia += 1 }
                while jb < eb, b[jb] == "0" { jb += 1 }
                // Magnitude (stripped length), then digit-wise, then less padding first
                // ("a1" before "a01", Finder's tie-break).
                if ea - ia != eb - jb { return ea - ia < eb - jb }
                var x = ia
                var y = jb
                while x < ea {
                    if a[x] != b[y] { return a[x].value < b[y].value }
                    x += 1
                    y += 1
                }
                if ea - i != eb - j { return ea - i < eb - j }
                i = ea
                j = eb
                continue
            }
            if a[i] != b[j] { return a[i].value < b[j].value }
            i += 1
            j += 1
        }
        return a.count - i < b.count - j
    }
    /// The running operation's task. Readable inside the module so a test can wait for a
    /// cancelled run's work to wind down instead of sleeping.
    private(set) var task: Task<Void, Never>?
    /// The running extraction's point of no return, shared with its extractor.
    private var extractGate: ExtractCommitGate?
    /// This run already said its Cancel came too late.
    private var reportedLateCancel = false
    /// The running create's Cancel (`CreateCancel`), while it runs.
    private var createCancel: CreateCancel?
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    /// Moves one file to the Trash. Injected so the test suite can sweep into a scratch
    /// folder instead of the user's real Trash; the app always uses `moveToTrash`.
    public typealias TrashItem = @MainActor (URL) throws -> Void
    private let trashItem: TrashItem

    /// Whether a folder can be listed. A sandboxed open of one `.par2` reaches only that
    /// file until the folder is granted; the tests stand in for that.
    var folderIsReadable: @Sendable (URL) -> Bool = {
        FileManager.default.isReadableFile(atPath: $0.path)
    }

    /// How many of the set's files had no surviving description when it was opened.
    private var missingDescriptionsAtOpen = 0

    public init(trashItem: @escaping TrashItem = OperationSession.moveToTrash) {
        self.trashItem = trashItem
    }

    /// The real Trash: what `AutoDeletePnn` uses in the app.
    public nonisolated static func moveToTrash(_ url: URL) throws {
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    public func start(_ route: SessionRoute, engine: any PAR2Engine, verifyOnly: Bool = false) {
        stopRun()
        reset(keepingDocument: true)
        runIsVerifyOnly = verifyOnly && route.mode == .verifyRepair
        // Only a verify/repair run may arm the post-process chain — a future create run
        // (Phase 6) ending green over a roster that names the source archive must NOT
        // auto-extract the set the user just protected.
        runKind = route.mode == .verifyRepair ? .verifyRepair : .extract
        if runKind == .verifyRepair { lastVerifyEndedGreen = false }
        setBusy(true)
        let stream = engine.run(route)
        task = Task { [weak self] in
            await self?.consume(stream)
            // A superseded run must not clobber the replacing run's state.
            guard !Task.isCancelled else { return }
            self?.setBusy(false)
        }
    }

    /// Runs the engine against whatever `open(_:)` loaded, minting fresh security-scoped
    /// bookmarks for the route. `autoRepair: false` is the awaiting-consent path (restored
    /// windows; explicit "Verify" runs) — the engine then stops at the verdict. `verifyOnly`
    /// is Operation ▸ Verify Only: it repairs nothing and does not post-process either.
    public func startVerify(
        using engine: any PAR2Engine, autoRepair: Bool = true, verifyOnly: Bool = false
    ) {
        guard let anchorURL else { return }
        // Last line of defence for the empty-file checksum defect: every repair in the app
        // funnels through here, so a flagged set can only ever be read. The UI hides Repair
        // as well, but a stale toolbar, a menu shortcut, or a restored route must not slip
        // past — this set's "damage" is an artifact of its own checksums.
        let refusedRepair = autoRepair && !verifyOnly ? emptyFileDefect : nil
        var route = SessionRoute(
            mode: .verifyRepair, autoRepair: autoRepair && !verifyOnly && refusedRepair == nil)
        // Retry remembers this session's already-OK PAR1 files and skips re-hashing them —
        // collected BEFORE start() resets the rows. (ROADMAP Phase 8 exit criterion)
        if parSet?.kind == .par1 {
            let sticky = rows.filter { $0.status.isTerminalOK }.map(\.name)
            if !sticky.isEmpty { route.assumeVerifiedNames = sticky }
        }
        mintBookmarks(into: &route, anchor: anchorURL)
        start(route, engine: engine, verifyOnly: verifyOnly)
        refreshSetFactsIfIncomplete(anchor: anchorURL, folderBookmark: route.folderBookmark)
        // After start(), which clears the log: the refusal has to survive into the run the
        // user is watching, not be wiped by the run it downgraded.
        if let refusedRepair {
            log.append(refusedRepair.logLine)
            log.append("Repair was not started: it would overwrite files that are intact.")
        }
        // Likewise the link note: it says which folder this run checks.
        if let note = checksumLinkNote { log.append(note) }
    }

    /// Mints the route's folder + anchor bookmarks. CRITICAL: the anchor bookmark is created
    /// WHILE the folder grant's security scope is active. When folder access comes from a
    /// FolderAccessStore bookmark remembered in a PREVIOUS launch (the second-launch flow:
    /// double-click data.par2 after the folder was granted once), the anchor file is reachable
    /// only inside that scope — minting its bookmark outside the scope returns nil and the run
    /// dies with "session has no anchor bookmark". (Phase 5 review)
    private func mintBookmarks(into route: inout SessionRoute, anchor: URL) {
        let folderBookmark = folderGrantBookmark()
        route.folderBookmark = folderBookmark
        if let folderBookmark { lastRunFolderBookmark = folderBookmark }
        if let folderBookmark, let scope = try? ScopedAccess.resolve(folderBookmark) {
            defer { if scope.didStart { scope.url.stopAccessingSecurityScopedResource() } }
            route.anchorBookmark = try? ScopedAccess.bookmark(for: anchor)
        } else {
            route.anchorBookmark = try? ScopedAccess.bookmark(for: anchor)
        }
    }

    /// The best available folder grant for engine I/O: the opened folder itself, or a
    /// previously remembered powerbox grant covering the anchor's folder. (ROADMAP Phase 3)
    private func folderGrantBookmark() -> Data? {
        if let openedURL,
            (try? openedURL.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        {
            return try? ScopedAccess.bookmark(for: openedURL)
        }
        guard let anchorURL else { return nil }
        return FolderAccessStore.bookmark(forFolder: anchorURL.deletingLastPathComponent())
    }

    /// Whether engine I/O would need a folder grant the session does not have — the trigger
    /// for the one-time "grant this folder" powerbox flow in the UI.
    public var needsFolderGrant: Bool {
        guard let anchorURL else { return false }
        if let openedURL,
            (try? openedURL.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        {
            return false
        }
        let folder = anchorURL.deletingLastPathComponent()
        if FolderAccessStore.bookmark(forFolder: folder) != nil { return false }
        return !FileManager.default.isReadableFile(atPath: folder.path)
    }

    /// The user's Cancel. An extraction already past its point of no return (moving its output
    /// into place, see `ExtractCommitGate`) is not stopped: it finishes as it would have, and the
    /// log says the Cancel came too late. A create that is writing is asked to stop and its run
    /// read to the end: the creator removes a set it had not finished, and keeps (and reports
    /// as created) one it had.
    public func cancel() {
        if isBusy, runKind == .create, docStatus == .creating, let createCancel,
            createCancel.isHeeded
        {
            createCancel.press()
            return
        }
        if isBusy, let extractGate, !extractGate.cancel() {
            if !reportedLateCancel {
                reportedLateCancel = true
                log.append(
                    "Too late to cancel: the extracted files were already being moved into place.")
            }
            return
        }
        stopRun()
    }

    /// Whether a create's Cancel was passed to its creator and the run has not ended yet: it
    /// ends cancelled or created, and a window that closed meanwhile has not seen which.
    public var isFinishingAfterCancel: Bool {
        isBusy && runKind == .create && createCancel?.isPressed == true
    }

    /// Returns once no run is going.
    public func untilIdle() async {
        guard isBusy else { return }
        await withCheckedContinuation { idleWaiters.append($0) }
    }

    /// Ends the current run now, if there is one: the user's Cancel that won, or a new run (or
    /// document) replacing it. An extraction that already committed keeps its placed output;
    /// only a run whose Cancel won delivered nothing.
    private func stopRun() {
        let cancelWon = extractGate?.cancel() ?? true
        task?.cancel()
        task = nil
        // The cancelled task's completion is discarded (`!Task.isCancelled` guard), so terminal
        // state must be restored here — otherwise the spinner sticks at busy/checking forever.
        if isBusy {
            setBusy(false)
            // The original's DocStatus3 — "Canceled." stays on screen, not a silent reset.
            // Unconditional while busy: a queued run cancelled before its engine claimed a
            // status is still a cancelled run. (ROADMAP Phase 8 polish)
            docStatus = .cancelled
            if runKind == .extract, placedURL == nil, cancelWon { withdrawUndeliveredRows() }
            recordRunEnd(wasCancelled: true, triggersPostProcess: false, willRetry: false)
            // A cancelled run ends the pipeline; the multi-open queue must not wait forever.
            runEnded += 1
        }
    }

    /// A cancelled extraction drops its event stream, so the extractor's own end-of-run row
    /// handling never arrives: nothing was placed (the extractor's staging folder is removed),
    /// so rows shown as extracted or extracting go back to "not extracted yet". Rows that
    /// failed or were skipped keep saying so.
    private func withdrawUndeliveredRows() {
        for i in rows.indices where rows[i].status == .ok || rows[i].status == .checking {
            rows[i].status = .pending
        }
        let line = "Nothing was extracted."
        if log.last != line { log.append(line) }
    }

    /// Starts an archive extraction (ROADMAP Phase 4). The roster, progress, statuses, and the
    /// placed-output URL all arrive through the same `EngineEvent` stream verify/repair uses,
    /// so the window renders extraction with the identical machinery.
    public func startExtract(
        _ route: SessionRoute,
        using extractor: any ArchiveExtractor,
        options: ExtractOptions = ExtractOptions(),
        password: any PasswordProvider,
        conflicts: any ConflictResolver,
        preservingHistory: Bool = false
    ) {
        stopRun()
        reset(keepingDocument: true, keepingLog: preservingHistory)
        runKind = .extract
        lastExtractionFullyDelivered = false
        if let data = route.anchorBookmark, let resolved = try? ScopedAccess.resolve(data) {
            // Record what we're extracting for the title bar / re-runs; the extractor manages
            // its own scoped access, so balance the resolve immediately.
            openedURL = resolved.url
            anchorURL = resolved.url
            anchorIsArchive = true
            if resolved.didStart { resolved.url.stopAccessingSecurityScopedResource() }
        }
        setBusy(true)
        // docStatus stays .waitingToStart until the engine's own .docStatusChanged(.extracting)
        // arrives — RAR runs serialize process-wide, so this run may be QUEUED behind another
        // window's extraction and must not claim to be extracting while it waits.
        // One gate per run, shared with the extractor (a caller may supply its own).
        var options = options
        let gate = options.commitGate ?? ExtractCommitGate()
        options.commitGate = gate
        extractGate = gate
        let stream = extractor.extract(
            route, options: options, password: password, conflicts: conflicts)
        task = Task { [weak self] in
            await self?.consume(stream)
            guard !Task.isCancelled else { return }
            self?.setBusy(false)
        }
    }

    /// Starts a PAR2 create operation (ROADMAP Phase 6). Streams the same `EngineEvent`s as
    /// verify/repair, so the window renders progress with identical machinery; on success the
    /// created `.par2` becomes `placedURL` (powering "Show in Finder").
    public func startCreate(_ request: CreateRequest, using creator: any Par2Creator) {
        stopRun()
        reset(keepingDocument: true)
        runKind = .create
        openedURL = request.parFile
        anchorURL = request.parFile
        anchorIsArchive = false
        setBusy(true)
        let cancel = CreateCancel()
        createCancel = cancel
        var request = request
        request.cancel = cancel
        // The engine emits .extractionPlaced(parFile) on success, which sets placedURL for
        // "Show in Finder" — the same machinery extraction uses.
        let stream = creator.create(request)
        task = Task { [weak self] in
            await self?.consume(stream)
            guard !Task.isCancelled else { return }
            self?.setBusy(false)
        }
    }

    /// The grant-aware verify entry point — menus, toolbar, and the open-chain all route
    /// through here so the one-time folder-grant flow can never be bypassed. (ROADMAP Phase 3)
    public func requestVerify(
        using engine: any PAR2Engine, autoRepair: Bool, verifyOnly: Bool = false
    ) {
        guard anchorURL != nil, !isBusy else { return }
        if needsFolderGrant {
            pendingGrantAction = .verify(autoRepair: autoRepair, verifyOnly: verifyOnly)
            awaitingFolderGrant = true
        } else {
            startVerify(using: engine, autoRepair: autoRepair, verifyOnly: verifyOnly)
        }
    }

    /// Grant Folder Access… after a declined grant: asks again for the verify the decline set
    /// aside, as it was asked for, or a verify with `autoRepair` when none was set aside.
    public func requestDeclinedVerify(using engine: any PAR2Engine, autoRepair: Bool) {
        let declined = declinedVerify
        requestVerify(
            using: engine, autoRepair: declined?.autoRepair ?? autoRepair,
            verifyOnly: declined?.verifyOnly ?? false)
    }

    /// Makes `url` this window's archive WITHOUT starting anything: the UI can then check
    /// `needsFolderGrant` and show the one-time folder grant BEFORE the extraction run is
    /// configured (destination panel, prompts). Two back-to-back open panels — destination,
    /// then grant — read as one dialog repeating, and cancelling the second silently killed
    /// the run (r/macapps report, 2026-07). Follow with `requestExtract`.
    public func stageArchive(_ url: URL) {
        stopRun()
        reset()
        openedURL = url
        anchorURL = url
        anchorIsArchive = true
        log.append("Opened archive \(url.lastPathComponent).")
    }

    /// The grant-aware extraction entry point (mirror of `requestVerify`).
    public func requestExtract(
        using extractor: any ArchiveExtractor,
        options: ExtractOptions = ExtractOptions(),
        password: any PasswordProvider,
        conflicts: any ConflictResolver,
        preservingHistory: Bool = false
    ) {
        guard anchorURL != nil, !isBusy else { return }
        if needsFolderGrant {
            pendingGrantAction = .extract(
                extractor: extractor, options: options, password: password, conflicts: conflicts,
                preservingHistory: preservingHistory)
            awaitingFolderGrant = true
        } else {
            startExtractFromAnchor(
                using: extractor, options: options, password: password, conflicts: conflicts,
                preservingHistory: preservingHistory)
        }
    }

    /// Post-processing: chains the just-verified set into extracting its archive payload
    /// WITHIN this session — the anchor moves to the archive, the log carries over, and the
    /// extraction streams through the same event machinery. (ROADMAP Phase 5)
    public func chainIntoArchive(
        _ archiveURL: URL,
        ruleName: String,
        using extractor: any ArchiveExtractor,
        options: ExtractOptions = ExtractOptions(),
        password: any PasswordProvider,
        conflicts: any ConflictResolver
    ) {
        guard !isBusy else { return }
        anchorURL = archiveURL
        anchorIsArchive = true
        log.append("Post-processing (\(ruleName)): extracting \(archiveURL.lastPathComponent).")
        requestExtract(
            using: extractor, options: options, password: password, conflicts: conflicts,
            preservingHistory: true)
    }

    /// Runs the extractor against the opened archive, minting fresh security-scoped bookmarks.
    private func startExtractFromAnchor(
        using extractor: any ArchiveExtractor,
        options: ExtractOptions = ExtractOptions(),
        password: any PasswordProvider,
        conflicts: any ConflictResolver,
        preservingHistory: Bool = false
    ) {
        guard let anchorURL else { return }
        var route = SessionRoute(mode: .extractArchive)
        mintBookmarks(into: &route, anchor: anchorURL)
        startExtract(
            route, using: extractor, options: options, password: password, conflicts: conflicts,
            preservingHistory: preservingHistory)
    }

    /// Surface an open/restore failure that happens before any parse can run (e.g. a restored
    /// window whose bookmark no longer resolves).
    public func reportOpenFailure(_ message: String) {
        docStatus = .notValid
        log.append(message)
    }

    /// The last run ended because the user declined the password prompt: recorded as a
    /// cancel (no completion notice, no failure announcement). An abandoned wrong-password
    /// retry also leaves `.passwordNeeded` as the error but is recorded as a failure, so it
    /// is not one.
    public var passwordPromptDeclined: Bool {
        !isBusy && lastError == .passwordNeeded && lastRunEnd?.wasCancelled == true
    }

    /// The window could not start the retry a wrong password asked for — the destination
    /// panel or the folder grant was cancelled — so the failed extraction is the outcome after
    /// all: the wrong password was a real failure. Records it as a finished, non-retried,
    /// NOT cancelled run (the completion notice and the queue settle on it) and leaves
    /// `.passwordNeeded` as the error so nothing reads the run as still retrying.
    public func abandonPasswordRetry() {
        guard lastError == .badPassword, !isBusy else { return }
        lastError = .passwordNeeded
        log.append("Extraction stopped: no new password attempt was started.")
        recordRunEnd(wasCancelled: false, triggersPostProcess: false, willRetry: false)
        runEnded += 1
    }

    /// Appends an informational line to the output pane (post-process decisions, etc.).
    public func note(_ line: String) {
        log.append(line)
    }

    /// Whether the run that just ended leaves this set's par files with nothing left to do —
    /// the `AutoDeletePnn` trigger. A RESTORE used them. An extraction from the set's window
    /// counts only when all of these hold: the window still holds a parsed set (an archive
    /// opened on its own has no par files to sweep), this document's last verify/repair
    /// ended green (the set needs no more recovery), and the extractor delivered the WHOLE
    /// payload (a partial run keeps its volumes, so their protection stays too). A plain
    /// all-OK verify does not count: the user may be keeping the set. (doc-01 §5.1; GitHub
    /// issue #3 review)
    public var parFilesAreDone: Bool {
        guard parSet != nil, !isBusy else { return false }
        switch runKind {
        case .verifyRepair:
            return docStatus == .restoredSuccessfully || docStatus == .restoredWithRenames
        case .extract:
            return docStatus == .extractedSuccessfully && lastExtractionFullyDelivered
                && lastVerifyEndedGreen
        case .create:
            return false
        }
    }

    /// `AutoDeletePnn` (doc-01 §5.1): moves the set's par files to the Trash — the ones the
    /// parser read plus every file in the folder whose header names this set
    /// (`ParSetMembers`). Trash-only by design, like the extractors' segment disposal: where
    /// the Trash is unavailable (some network volumes) files are LEFT IN PLACE and logged,
    /// never permanently deleted. Runs itself at the end of a run when
    /// `trashesParFilesWhenDone` is on and `parFilesAreDone`.
    public func trashParFiles() {
        guard let parSet, !parSet.parFiles.isEmpty else { return }
        parFilesSwept = true
        // The par files live beside the data files — bracket in the same folder grant the
        // engine runs use (the open scope may have lapsed by the time the run ends).
        var scopeURL: URL?
        if let bookmark = folderGrantBookmark() ?? lastRunFolderBookmark,
            let scope = try? ScopedAccess.resolve(bookmark), scope.didStart
        {
            scopeURL = scope.url
        }
        defer { scopeURL?.stopAccessingSecurityScopedResource() }

        var trashed = 0
        var failed = 0
        for url in ParSetMembers.files(of: parSet) {
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            do {
                try trashItem(url)
                trashed += 1
            } catch {
                failed += 1
            }
        }
        if trashed > 0 {
            log.append("Moved \(trashed) PAR file\(trashed == 1 ? "" : "s") to the Trash.")
        }
        if failed > 0 {
            log.append(
                "\(failed) PAR file\(failed == 1 ? "" : "s") could not be moved to the Trash and \(failed == 1 ? "was" : "were") left in place."
            )
        }
    }

    /// A restored extraction window: surface what it was showing, but never re-extract
    /// without consent (the same principle as restored verify windows; ROADMAP Phase 3).
    public func noteRestoredArchive(_ url: URL) {
        openedURL = url
        anchorURL = url
        anchorIsArchive = true
        log.append(
            "Archive \(url.lastPathComponent) — use the Extract button to extract it again.")
    }

    private func setBusy(_ busy: Bool) {
        isBusy = busy
        OperationRegistry.shared.setBusy(busy, session: self)
        if !busy {
            let waiters = idleWaiters
            idleWaiters = []
            for waiter in waiters { waiter.resume() }
        }
    }

    // MARK: - Opening a set (native parse, then optional auto-verify)

    /// Opens a `.par2` / `.par` / `.pNN` file — or a folder holding sets — and populates the
    /// file table and header from the native read-only parser. When `thenVerifyUsing` is given
    /// (fresh user-initiated opens), a verify chains automatically after a successful parse —
    /// the MacPAR open → verify → repair loop. Restored windows pass nil: they must never
    /// auto-fire a destructive repair without consent. (ROADMAP Phase 3)
    ///
    /// A folder (v1.3): `anchor`, when given, is the set to open inside it — a window opened
    /// for one of a folder's sets keeps the folder as what it opened, so the folder's grant
    /// covers the set wherever in the tree it lives. Without one, the folder is scanned
    /// (`FolderSetScanner`, into subfolders when `includingSubfolders`), the nearest set opens
    /// here, and with `reportsOtherSets` the rest are published in `otherSets`.
    public func open(
        _ url: URL,
        anchor: URL? = nil,
        thenVerifyUsing engine: (any PAR2Engine)? = nil,
        autoRepair: Bool = true,
        includingSubfolders: Bool = true,
        reportsOtherSets: Bool = false,
        fallingBackWhenAnchorIsGone: Bool = false,
        openedThroughLink linkPath: String? = nil
    ) {
        stopRun()
        reset()
        setBusy(true)
        docStatus = .checking
        // The route carries the link when a bookmark resolved it; a URL opened directly
        // may still be the link itself.
        let isLink =
            (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
        let openedLink = linkPath ?? (isLink ? url.path : nil)
        let folderIsReadable = folderIsReadable
        task = Task { [weak self] in
            let outcome = await Self.parse(
                url: url, anchor: anchor, includingSubfolders: includingSubfolders,
                fallingBack: fallingBackWhenAnchorIsGone, folderIsReadable: folderIsReadable)
            guard let self, !Task.isCancelled else { return }
            self.parSet = outcome.parSet
            self.missingDescriptionsAtOpen = outcome.missingDescriptions
            self.checksumFormat = outcome.checksumFormat
            self.checksumList = outcome.checksumList
            self.openedURL = url
            self.anchorURL = outcome.anchorURL
            self.openedSetPath = outcome.setPathInFolder
            self.anchorIsArchive = false
            self.rows = Self.displaySorted(outcome.rows)
            self.rosterBytes = Self.totalBytes(of: outcome.rows)
            // first-wins, never trap: row ids are unique by construction, but they derive from
            // untrusted input — Dictionary(uniqueKeysWithValues:) would crash on a duplicate.
            self.indexByID = Dictionary(
                outcome.rows.enumerated().map { ($1.id, $0) },
                uniquingKeysWith: { first, _ in first })
            self.log.append(contentsOf: outcome.logLines)
            if let openedLink, outcome.checksumFormat != nil {
                self.checksumOpenedLink = openedLink
                if let note = self.checksumLinkNote { self.log.append(note) }
            }
            self.docStatus = outcome.docStatus
            self.setBusy(false)
            if reportsOtherSets, !outcome.otherSets.isEmpty {
                let count = outcome.otherSets.count
                let others =
                    count == 1
                    ? "the other one opens in its own window"
                    : "the other \(count) open in their own windows"
                self.log.append(
                    "“\(url.lastPathComponent)” holds \(count + 1) PAR sets; \(others).")
                self.otherSets = outcome.otherSets
                self.otherSetsFound += 1
            }
            // Both kinds auto-verify now — PAR1 runs through the native engine (Phase 8).
            // A set with the empty-file checksum defect is the one exception: it opens
            // read-only, because its verdict would be wrong and auto-repair would act on it.
            // A usable checksum file auto-checks the same way.
            let runnable =
                (outcome.parSet != nil && outcome.parSet?.emptyFileDefect == nil)
                || outcome.checksumList != nil
            if let engine, runnable {
                if self.needsFolderGrant {
                    // The UI presents the one-time "grant this folder" powerbox panel.
                    self.pendingGrantAction = .verify(autoRepair: autoRepair, verifyOnly: false)
                    self.awaitingFolderGrant = true
                } else {
                    self.startVerify(using: engine, autoRepair: autoRepair)
                }
            } else {
                // Parse-only end (no engine, parse failure, or PAR1): nothing else will
                // start itself — the multi-open queue may move on.
                self.runEnded += 1
            }
        }
    }

    /// The folder grant was given (and persisted by the caller); run the deferred action.
    public func folderGrantResolved(using engine: any PAR2Engine) {
        awaitingFolderGrant = false
        let action = pendingGrantAction
        pendingGrantAction = nil
        switch action {
        case .extract(let extractor, let options, let password, let conflicts, let history):
            startExtractFromAnchor(
                using: extractor, options: options, password: password, conflicts: conflicts,
                preservingHistory: history)
        case .verify(let autoRepair, let verifyOnly):
            startVerify(using: engine, autoRepair: autoRepair, verifyOnly: verifyOnly)
        case nil:
            startVerify(using: engine, autoRepair: true)
        }
    }

    /// The grant was obtained (or turned out to be held already) OUTSIDE the deferred-action
    /// flow — the synchronous grant-first path for archives. Clears the consent state so the
    /// banner, status line, and File-menu item stop claiming access is missing even if the
    /// run that follows is cancelled at its destination panel. (v1.0.1 review)
    public func folderGrantSatisfied() {
        guard docStatus == .folderAccessNeeded else { return }
        docStatus = .waitingToStart
        log.append("Folder access granted.")
    }

    /// The user declined the folder grant; stay open in parse-only mode. The status line
    /// says so (the log pane is hidden by default, and a window stuck on a waiting status line
    /// with no explanation was the r/macapps report, 2026-07) — the UI reacts to
    /// `.folderAccessNeeded` with a banner and a "Grant Folder Access…" button.
    public func folderGrantDeclined() {
        awaitingFolderGrant = false
        let wasExtract =
            if case .extract = pendingGrantAction { true } else { anchorIsArchive }
        if case .verify(let autoRepair, let verifyOnly) = pendingGrantAction {
            declinedVerify = (autoRepair, verifyOnly)
        }
        pendingGrantAction = nil
        docStatus = .folderAccessNeeded
        log.append(
            wasExtract
                ? "Folder access not granted — extraction needs access to the archive's folder to read all volumes and write the output. Click Grant Folder Access… to continue."
                : "Folder access not granted — verify would report every data file as missing. Click Grant Folder Access… to continue, or open the enclosing folder."
        )
        // The declined grant ends this window's pipeline.
        runEnded += 1
    }

    private struct ParseOutcome: Sendable {
        var parSet: ParSet?
        var checksumFormat: ChecksumFormat?
        var checksumList: ChecksumList?
        var anchorURL: URL?
        var rows: [FileEntry] = []
        var docStatus: DocStatus = .waitingToStart
        var logLines: [String] = []
        var otherSets: [URL] = []
        var setPathInFolder: String?
        var missingDescriptions = 0
    }

    /// A window restored at launch (parse only, never a run, never more windows): reopens the
    /// set it showed inside `folder` — `setPath` as `openedSetPath` recorded it — or, for a
    /// window saved before that was recorded, the set a fresh open of the folder would take
    /// first with the current setting. Precedence is the fresh open's: a PAR set wherever the
    /// scan reaches beats a checksum file at the top. (v1.3)
    ///
    /// When the saved set is gone — the normal case after a run whose PAR files went to the
    /// Trash — the window shows what a fresh open of the folder would, never more windows.
    public func reopen(folder: URL, setPath: String?, includingSubfolders: Bool) {
        let anchor = setPath.flatMap { $0.isEmpty ? nil : folder.appendingPathComponent($0) }
        reopen(folder: folder, anchor: anchor, includingSubfolders: includingSubfolders)
    }

    /// `reopen` for a window whose route names the set itself (one a folder-open fanned out):
    /// `anchor` is where its bookmark resolves now, nil when it no longer resolves.
    public func reopen(folder: URL, anchor: URL?, includingSubfolders: Bool) {
        open(
            folder, anchor: anchor, includingSubfolders: includingSubfolders,
            fallingBackWhenAnchorIsGone: true)
    }

    /// Runs off the main actor. Brackets the work in a security-scoped grant (drag-drop and
    /// dock-open URLs are not auto-scoped — ARCHITECTURE.md §5.2), then dispatches on file type.
    private nonisolated static func parse(
        url: URL, anchor explicitAnchor: URL?, includingSubfolders: Bool, fallingBack: Bool,
        folderIsReadable: @Sendable (URL) -> Bool
    ) async -> ParseOutcome {
        let scope = beginScopedAccess(url)
        defer { scope.end() }

        var outcome = ParseOutcome()
        do {
            var found: URL?
            let isFolder =
                (try? scope.url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            var scansFolder = isFolder && explicitAnchor == nil
            if let explicitAnchor {
                // Only a set inside the opened folder: a route is persisted data.
                let folder = scope.url.standardizedFileURL.path
                let path = explicitAnchor.standardizedFileURL.path
                let inside = path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
                let exists =
                    (try? explicitAnchor.resourceValues(forKeys: [.isRegularFileKey]))?
                    .isRegularFile == true
                if inside, exists {
                    found = explicitAnchor
                } else if fallingBack, isFolder {
                    // A restored window whose set is gone (or was moved out, to the Trash):
                    // show what the folder holds now.
                    outcome.logLines.append(
                        "“\(explicitAnchor.lastPathComponent)” is no longer in “\(scope.url.lastPathComponent)”; showing what the folder holds now."
                    )
                    scansFolder = true
                } else {
                    found = inside ? explicitAnchor : nil
                }
            }
            if scansFolder {
                let scan = FolderSetScanner.scan(
                    scope.url, includingSubfolders: includingSubfolders)
                if let note = scan.limitNote { outcome.logLines.append(note) }
                found = scan.anchors.first ?? anchorFile(for: scope.url)
                outcome.otherSets = Array(scan.anchors.dropFirst())
                // A PAR set protects its files; a checksum file only lists them. When the scan
                // found a set, a checksum file at the top is not opened — say so, not silently.
                if !scan.anchors.isEmpty, let skipped = topChecksumFile(in: scope.url) {
                    outcome.logLines.append(
                        "“\(skipped.lastPathComponent)” was not opened: the folder holds PAR sets, which check the same kind of files and can repair them. Open it on its own to check it."
                    )
                }
            } else if explicitAnchor == nil {
                found = anchorFile(for: scope.url)
            }
            guard let anchor = found else {
                outcome.docStatus = .notValid
                outcome.logLines.append("No PAR file found at \(scope.url.lastPathComponent).")
                return outcome
            }
            outcome.anchorURL = anchor
            if isFolder {
                outcome.setPathInFolder = relativePath(of: anchor, inFolder: scope.url)
            }
            if let format = ChecksumFormat(url: anchor) {
                outcome.checksumFormat = format
                do {
                    let list = try ChecksumFileParser.load(anchor)
                    outcome.checksumList = list
                    outcome.rows = list.entries.map { FileEntry(id: $0.id, name: $0.name) }
                    outcome.logLines = list.logLines(fileName: anchor.lastPathComponent)
                    outcome.docStatus = .waitingToStart
                } catch {
                    let reason =
                        (error as? ChecksumFileError)
                        ?? .unreadable(error.localizedDescription)
                    outcome.docStatus = .notChecksumFile
                    outcome.logLines = [reason.message(fileName: anchor.lastPathComponent)]
                }
                return outcome
            }
            if anchor.pathExtension.lowercased() == "par2" {
                // The recovery volumes beside the opened file are read only if the folder can
                // be listed: inside a grant remembered in an earlier launch, or an opened
                // folder. Otherwise the recovery count is not known until the folder is
                // granted and the set is read again (`refreshSetFactsIfIncomplete`).
                let (loaded, readable) = loadSetWithFolderAccess(
                    anchor: anchor, folderIsReadable: folderIsReadable)
                let set = try loaded.get()
                let parSet = ParSet(par2: set, anchor: anchor).with(recoveryCountKnown: readable)
                outcome.parSet = parSet
                outcome.missingDescriptions = set.missingDescriptionIDs.count
                outcome.rows = parSet.files
                outcome.logLines.append(
                    "Loaded the PAR2 set: \(Self.count(set.sourceFiles.count, "file")).")
                if let creator = set.creator { outcome.logLines.append("Creator: \(creator)") }
                if set.corruptPacketCount > 0 {
                    outcome.logLines.append(
                        "Skipped \(Self.count(set.corruptPacketCount, "corrupt packet candidate")) in the folder's .par2 files."
                    )
                }
                let missing = set.missingDescriptionIDs.count
                if missing > 0 {
                    outcome.logLines.append(
                        "\(Self.count(missing, "file")) in the recovery set \(missing == 1 ? "has" : "have") no surviving description — totals are a lower bound."
                    )
                }
                for stopped in set.scanStoppedEarly {
                    outcome.logLines.append(
                        "Stopped reading \"\(stopped.lastPathComponent)\" early: it holds more damaged packet headers than a damaged file would, so packets after that point were not used."
                    )
                }
                if let defect = parSet.emptyFileDefect {
                    // Nothing may run against this set: verifying it would call intact files
                    // damaged and repairing would overwrite them. (`Par2EmptyFileDefect`)
                    // One line: the banner explains, the log records which files.
                    outcome.docStatus = .unreliableChecksums
                    outcome.logLines.append(defect.logLine)
                    return outcome
                }
            } else {
                // A damaged index falls back to an intact file of the set for its file list,
                // as the engine does, so the window shows the files and verifies them.
                let resolved = try Par1Roster.resolve(anchor: anchor)
                let archive = resolved.archive
                let parSet = ParSet(par1: archive, file: anchor)
                outcome.parSet = parSet
                outcome.rows = parSet.files
                outcome.logLines.append(
                    "Loaded the PAR1 set: \(Self.count(archive.files.count, "file")) (volume \(archive.volumeNumber))."
                )
                outcome.logLines.append(contentsOf: resolved.notes)
            }
            outcome.docStatus = .waitingToStart
        } catch {
            outcome.docStatus = .notValid
            outcome.logLines.append("Could not read PAR data: \(error)")
        }
        return outcome
    }

    /// A dropped/opened folder anchors on the first index-looking `.par2` inside it (then any
    /// `.par2`, then a PAR1 `.par`, then an `.sfv`, then an `.md5`); a file anchors on itself
    /// when it has a PAR or checksum-file extension.
    /// `anchor`'s path below `folder` (standardized, byte prefix); nil when it is not below it.
    private nonisolated static func relativePath(of anchor: URL, inFolder folder: URL) -> String? {
        let base = folder.standardizedFileURL.path
        let prefix = base.hasSuffix("/") ? base : base + "/"
        let path = anchor.standardizedFileURL.path
        guard path.hasPrefix(prefix), path.count > prefix.count else { return nil }
        return String(path.dropFirst(prefix.count))
    }

    /// The first `.sfv` (then `.md5`) regular file directly in `folder`, by name.
    private nonisolated static func topChecksumFile(in folder: URL) -> URL? {
        guard
            let entries = try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles])
        else { return nil }
        let files = entries.filter {
            (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        return files.first { $0.pathExtension.lowercased() == "sfv" }
            ?? files.first { $0.pathExtension.lowercased() == "md5" }
    }

    nonisolated static func anchorFile(for url: URL) -> URL? {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
        guard values?.isDirectory == true else {
            let ext = url.pathExtension.lowercased()
            let isPar1Volume =
                ext.count == 3 && ext.first == "p" && ext.dropFirst().allSatisfy(\.isNumber)
            let isChecksumFile = ChecksumFormat(fileExtension: ext) != nil
            return (ext == "par2" || ext == "par" || isPar1Volume || isChecksumFile) ? url : nil
        }
        guard
            let entries = try? FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: nil)
        else { return nil }
        // contentsOfDirectory order is unspecified — sort first so which set anchors a
        // folder-open is deterministic.
        let par2s = entries.filter { $0.pathExtension.lowercased() == "par2" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        if let index = par2s.first(where: {
            Par2VolumeName.parse(filename: $0.lastPathComponent)?.role == .index
        }) {
            return index
        }
        if let any = par2s.first {
            return any
        }
        let sorted = entries.sorted { $0.lastPathComponent < $1.lastPathComponent }
        // A PAR set protects its files; a checksum file only lists them, so it anchors a
        // folder only when the folder holds no set. Plain files only, so a folder named
        // `x.sfv` is not taken for one.
        func firstFile(_ ext: String) -> URL? {
            sorted.first {
                $0.pathExtension.lowercased() == ext
                    && (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile
                        == true
            }
        }
        return sorted.first { $0.pathExtension.lowercased() == "par" }
            ?? firstFile("sfv") ?? firstFile("md5")
    }

    /// Reads the PAR2 set `anchor` belongs to inside the remembered grant on its folder, when
    /// there is one, and says whether the folder could be listed while it did.
    private nonisolated static func loadSetWithFolderAccess(
        anchor: URL, folderIsReadable: @Sendable (URL) -> Bool
    ) -> (Result<Par2RecoverySet, any Error>, Bool) {
        let folder = anchor.deletingLastPathComponent()
        return FolderAccessStore.withAccess(toFolder: folder) {
            (Result { try Par2Parser.loadSet(anchor: anchor) }, folderIsReadable(folder))
        }
    }

    /// A set first read without its folder in reach is read again once a run starts with
    /// the folder granted, so the header shows the whole set's recovery blocks and totals.
    /// Runs beside the run, off the main actor; the result is dropped if the window has
    /// moved on to another document meanwhile.
    private func refreshSetFactsIfIncomplete(anchor: URL, folderBookmark: Data?) {
        guard let parSet, parSet.kind == .par2, !parSet.recoveryCountKnown else { return }
        let setID = parSet.id
        let readable = folderIsReadable
        let missingBefore = missingDescriptionsAtOpen
        Task { [weak self] in
            let reread = await Self.reread(
                anchor: anchor, folderBookmark: folderBookmark, folderIsReadable: readable)
            guard let self, let reread, let current = self.parSet, current.id == setID,
                self.anchorURL == anchor
            else { return }
            self.parSet = current.refreshed(from: reread.parSet)
            self.missingDescriptionsAtOpen = reread.missing
            guard reread.parSet.recoveryCountKnown else { return }
            let blocks = reread.parSet.recoveryBlocksAvailable
            self.log.append(
                "Read the set again with access to its folder: \(blocks) recovery block\(blocks == 1 ? "" : "s")."
            )
            if reread.missing > 0 {
                self.log.append(
                    "\(Self.count(reread.missing, "file")) in the recovery set still \(reread.missing == 1 ? "has" : "have") no surviving description."
                )
            } else if missingBefore > 0 {
                self.log.append("Every file in the recovery set has its description.")
            }
        }
    }

    private nonisolated static func reread(
        anchor: URL, folderBookmark: Data?, folderIsReadable: @Sendable (URL) -> Bool
    ) async -> (parSet: ParSet, missing: Int)? {
        var started: URL?
        if let folderBookmark, let scope = try? ScopedAccess.resolve(folderBookmark),
            scope.didStart
        {
            started = scope.url
        }
        defer { started?.stopAccessingSecurityScopedResource() }
        let (loaded, readable) = loadSetWithFolderAccess(
            anchor: anchor, folderIsReadable: folderIsReadable)
        guard let set = try? loaded.get() else { return nil }
        let parSet = ParSet(par2: set, anchor: anchor).with(recoveryCountKnown: readable)
        return (parSet, set.missingDescriptionIDs.count)
    }

    private struct Scope: Sendable {
        let url: URL
        let didStart: Bool
        func end() {
            if didStart { url.stopAccessingSecurityScopedResource() }
        }
    }

    private nonisolated static func beginScopedAccess(_ url: URL) -> Scope {
        // Round-trip through a security-scoped bookmark when possible (dropped URLs need it);
        // fall back to direct access (fileImporter URLs are scoped already).
        if let bookmark = try? ScopedAccess.bookmark(for: url),
            let resolved = try? ScopedAccess.resolve(bookmark)
        {
            return Scope(url: resolved.url, didStart: resolved.didStart)
        }
        return Scope(url: url, didStart: url.startAccessingSecurityScopedResource())
    }

    /// What a failed start tells the user. The extractors' launch failures are internal
    /// wording ("session has no archive bookmark"), so an extraction gets a sentence of its
    /// own; any other run keeps its engine's reason ("output already exists").
    nonisolated static func launchFailureSentence(_ reason: String, extracting: Bool) -> String {
        guard extracting else { return "Could not start the operation: \(reason)" }
        switch reason {
        case "session has no archive bookmark":
            return
                "ModernPAR could not reach the archive. Open it again; if it is on a disk that was disconnected, connect the disk first."
        case "destination must be chosen before extraction starts":
            return "No folder was chosen for the extracted files. Click Extract and choose one."
        default:
            return "The extraction could not start. Show the Log for the details."
        }
    }

    /// A run that ended in failure reads as failed, whatever status it had reached: an
    /// extractor can fail in its list pass, before it announces `.extracting`, and the status
    /// line, the failure notice and the spoken announcement all go by a failure status. A
    /// failure status the engine already published is the more specific verdict and stands.
    private func settleFailure(verifyFallback: DocStatus) {
        guard !docStatus.isFailureEndState else { return }
        switch runKind {
        case .verifyRepair: docStatus = verifyFallback
        case .extract: docStatus = .extractionFailed
        case .create: docStatus = .createFailed
        }
    }

    /// For an extraction that failed after placing some or all of its files: what became of
    /// each row. Nil when nothing was placed, or no row was extracted.
    private func partialDelivery() -> ExtractTally? {
        guard runKind == .extract, placedURL != nil else { return nil }
        var extracted = 0
        var failed = 0
        var skipped = 0
        var notReached = 0
        for row in rows {
            switch row.status {
            case .ok: extracted += 1
            case .notInSet: skipped += 1
            case .unrecoverableCorrupt, .unrecoverableMissing: failed += 1
            default: notReached += 1
            }
        }
        guard extracted > 0 else { return nil }
        return ExtractTally(
            extracted: extracted, failed: failed, skipped: skipped, notReached: notReached)
    }

    /// "1 file", "3 files": a count for the log, with its noun in the right number.
    nonisolated static func count(_ count: Int, _ singular: String) -> String {
        "\(count) \(count == 1 ? singular : singular + "s")"
    }

    private func recordRunEnd(wasCancelled: Bool, triggersPostProcess: Bool, willRetry: Bool) {
        runEndSequence += 1
        let kind: RunEnd.Kind
        switch runKind {
        case .verifyRepair: kind = .verifyRepair
        case .extract: kind = .extract
        case .create: kind = .create
        }
        lastRunEnd = RunEnd(
            sequence: runEndSequence, kind: kind, status: docStatus, wasCancelled: wasCancelled,
            triggersPostProcess: triggersPostProcess, willRetry: willRetry)
    }

    /// `keepingDocument` preserves the parsed set, header, and anchor across an engine run
    /// (the engine re-emits the roster; the document identity does not change). `keepingLog`
    /// carries the output pane across a CHAINED operation (verify → post-process extraction)
    /// so the user sees the whole pipeline's history. (ROADMAP Phase 5)
    private func reset(keepingDocument: Bool = false, keepingLog: Bool = false) {
        rows.removeAll(keepingCapacity: true)
        rosterBytes = 0
        indexByID.removeAll(keepingCapacity: true)
        docStatus = .waitingToStart
        progress = 0
        if !keepingLog {
            log.removeAll(keepingCapacity: true)
        }
        placedURL = nil
        lastError = nil
        failureReason = nil
        declinedVerify = nil
        extractGate = nil
        reportedLateCancel = false
        createCancel = nil
        if !keepingDocument {
            parSet = nil
            checksumFormat = nil
            checksumList = nil
            checksumOpenedLink = nil
            openedURL = nil
            anchorURL = nil
            anchorIsArchive = false
            // A new document in a reused window: an earlier extraction must not leave the
            // file list reading as an archive (`fileListKind`) before any run starts.
            runKind = .verifyRepair
            parFilesSwept = false
            otherSets = []
            openedSetPath = nil
            lastRunFolderBookmark = nil
            lastVerifyEndedGreen = false
            lastExtractionFullyDelivered = false
        }
    }

    /// Events are applied as they arrive — @Observable already coalesces SwiftUI invalidation
    /// per main-runloop turn, so count-based batching only delayed the first paint (the roster
    /// sat unapplied until 256 events accumulated). If profiling at the 32k-row scale test
    /// (Phase 3) shows pressure, reintroduce a TIME-based flush, never a count threshold.
    private func consume(_ stream: AsyncStream<EngineEvent>) async {
        for await event in stream {
            guard !Task.isCancelled else { return }
            apply([event])
        }
    }

    /// Saturates instead of trapping: sizes come from the file system and from untrusted
    /// PAR packets.
    nonisolated static func totalBytes(of files: [FileEntry]) -> UInt64 {
        files.reduce(UInt64(0)) { sum, file in
            let (next, overflow) = sum.addingReportingOverflow(file.sizeBytes)
            return overflow ? UInt64.max : next
        }
    }

    /// Fold one coalesced batch of events into the model in a single pass. Internal rather
    /// than private so the 32k-row scale test can time the fold on its own, without the
    /// stream's suspension points. (ARCHITECTURE.md §4.2)
    func apply(_ batch: [EngineEvent]) {
        for event in batch {
            switch event {
            case .scanningStarted:
                docStatus = .checking
            case .filesDiscovered(let files):
                // Finder-style ordering (".sit.2" before ".sit.10") regardless of which
                // engine emitted the roster — statuses key on row ids, so display order is
                // free to differ from the wire order. (ROADMAP Phase 8 polish)
                rows = Self.displaySorted(files)
                rosterBytes = Self.totalBytes(of: files)
                indexByID = Dictionary(
                    rows.enumerated().map { ($1.id, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
            case .fileStatusChanged(let id, let status):
                if let i = indexByID[id] {
                    rows[i].status = status
                    // A count belongs to a damaged/missing row only: recovery, a rename, or a
                    // re-check clears it, so a repaired file never shows a stale need. Guarded
                    // so the common all-OK sweep stays one mutation per event at 32k rows.
                    if !status.isDamagedOrMissing, rows[i].blocksNeeded != 0 {
                        rows[i].blocksNeeded = 0
                    }
                }
            case .fileBlocksNeeded(let id, let blocks):
                if let i = indexByID[id], rows[i].status.isDamagedOrMissing {
                    rows[i].blocksNeeded = max(0, blocks)
                }
            case .overallProgress(let fraction):
                progress = fraction
            case .logLine(let line):
                log.append(line)
            case .docStatusChanged(let status):
                docStatus = status
            case .extractionPlaced(let url):
                placedURL = url
            case .emptyFileDefectFound(let defect):
                if parSet?.kind == .par2 { parSet = parSet?.with(emptyFileDefect: defect) }
            case .finished(let result):
                progress = 1
                if case .failure(let error) = result {
                    lastError = error
                    // Why it failed, in a sentence, when there is one.
                    var failureLine: String?
                    switch error {
                    case .cancelled:
                        // Either cancel() already restored terminal state (task cancellation),
                        // or the ENGINE reported a user-cancel (e.g. Cancel at the destination-
                        // conflict dialog) — then the running status must be cleared here or
                        // the window shows "Extracting files…" forever. Likewise a run that
                        // was cancelled before it claimed a status.
                        if docStatus == .checking || docStatus == .repairing
                            || docStatus == .extracting || docStatus == .creating
                            || docStatus == .waitingToStart
                        {
                            docStatus = .cancelled
                        }
                    case .notImplemented:
                        docStatus = .internalError
                        failureLine = "Operation failed: not implemented yet."
                        log.append("Operation failed: not implemented yet.")
                    case .launchFailed(let reason):
                        // A verdict the engine already published (the create engine's
                        // .createFailed, the checksum engine's .notChecksumFile) stands.
                        settleFailure(verifyFallback: .notValid)
                        // The log keeps the engine's words; the status area gets a sentence
                        // the user can act on.
                        failureLine = Self.launchFailureSentence(
                            reason, extracting: runKind == .extract)
                        log.append("Could not start the operation: \(reason)")
                    case .engine(let code, let message):
                        settleFailure(verifyFallback: .internalError)
                        // The extractors log their reason themselves, just before finishing:
                        // the window shows it once.
                        if log.last != message {
                            log.append("Engine failed (code \(code)): \(message)")
                        }
                        failureLine = message
                    case .passwordNeeded:
                        docStatus = .extractionFailed
                        failureLine =
                            "This archive is password-protected — enter the password to extract it."
                        log.append(
                            "This archive is password-protected — enter the password to extract it."
                        )
                    case .badPassword:
                        docStatus = .extractionFailed
                        failureLine = "The password is wrong (or the encrypted data is damaged)."
                        log.append("The password is wrong (or the encrypted data is damaged).")
                    case .volumeMissing(let name):
                        docStatus = .extractionFailed
                        failureLine = "A required volume is missing: \(name)"
                        log.append("A required volume is missing: \(name)")
                    }
                    // Every failure that has a reason shows it after the status line. Only an
                    // extraction's reasons are sentences meant for the user.
                    if runKind == .extract { failureReason = failureLine }
                    // Some files were placed before the archive failed: say the result is
                    // partial, not a bare failure.
                    if docStatus == .extractionFailed, let tally = partialDelivery() {
                        docStatus = .extractedPartly(tally)
                    }
                }
                // Terminal state must be atomic from an observer's perspective: the UI's
                // retry-on-badPassword fires on lastError and guards on !isBusy, so busy must
                // clear in the SAME main-actor job that published the error (the post-consume
                // setBusy(false) is a backstop that runs a suspension point later).
                setBusy(false)
                // What the sweep below (and any later extraction's) needs to know about how
                // this run really ended.
                if case .success(let summary) = result {
                    switch runKind {
                    case .verifyRepair:
                        lastVerifyEndedGreen = [
                            .allFilesOK, .allFilesOKWithRenames, .restoredSuccessfully,
                            .restoredWithRenames,
                        ].contains(docStatus)
                    case .extract:
                        lastExtractionFullyDelivered = summary.payloadFullyDelivered
                    case .create:
                        if createCancel?.isPressed == true {
                            log.append(
                                "Too late to cancel: the PAR set was already written, so it was kept."
                            )
                        }
                    }
                }
                // AutoDeletePnn before the post-process chain fires: a restore's par files are
                // done with, and so are a set's once its payload extracted. Same main-actor
                // job as the terminal status, so a window that closes on that status
                // (AutoCloseDocument) has already swept. At most once per document.
                if case .success = result, trashesParFilesWhenDone, !parFilesSwept,
                    parFilesAreDone
                {
                    trashParFiles()
                }
                // A green verify/repair end is the post-processing trigger (ROADMAP Phase 5).
                // Extraction runs never bump it — a chained extraction must not re-chain.
                var triggersPostProcess = false
                if case .success = result, runKind == .verifyRepair, !runIsVerifyOnly,
                    docStatus.isGreenEndState
                {
                    triggersPostProcess = true
                }
                var wasCancelled = false
                var willRetry = false
                if case .failure(let error) = result {
                    // Declining the password prompt is the user's own cancel, not a failure.
                    wasCancelled = error == .cancelled || error == .passwordNeeded
                    // The window re-prompts and re-runs a wrong-password extraction.
                    willRetry = error == .badPassword && runKind == .extract
                }
                recordRunEnd(
                    wasCancelled: wasCancelled, triggersPostProcess: triggersPostProcess,
                    willRetry: willRetry)
                if triggersPostProcess {
                    postProcessReady += 1
                }
                // Settlement signal LAST: by the time the queue's deferred check runs, any
                // chain or retry the UI fires off this event has already re-marked busy.
                runEnded += 1
            }
        }
    }
}

extension Par2EmptyFileDefect {
    /// The defect in one log line: what is wrong, which files it touches, and that the set
    /// is only ever verified. The window's banner carries the explanation.
    public var logLine: String {
        let empties = Self.shortList(emptyMemberNames)
        let shifted = Self.shortList(shiftedMemberNames)
        let file = emptyMemberNames.count == 1 ? "file" : "files"
        return
            "This set records wrong checksums: ModernPAR 1.0.1 or earlier made it with the empty \(file) \(empties), which shifted the checksums of \(shifted). It is only verified, never repaired; the files are most likely intact."
    }

    /// Up to three quoted names, then how many more.
    nonisolated static func shortList(_ names: [String]) -> String {
        let shown = names.prefix(3).map { "“\($0)”" }
        let more = names.count - shown.count
        switch (shown.count, more) {
        case (0, _): return "no files"
        case (1, 0): return shown[0]
        case (2, 0): return "\(shown[0]) and \(shown[1])"
        case (_, 0): return shown.dropLast().joined(separator: ", ") + ", and \(shown[2])"
        default: return shown.joined(separator: ", ") + ", and \(more) more"
        }
    }
}
