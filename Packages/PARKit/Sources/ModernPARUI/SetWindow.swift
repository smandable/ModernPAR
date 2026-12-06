import AppKit
import ModernPARCore
import SwiftUI
import UniformTypeIdentifiers

/// One window per `SessionRoute`; owns the window's `OperationSession` and reproduces the core
/// MacPAR loop: open → auto-verify → auto-repair, with live per-file status and cancellation.
/// (ARCHITECTURE.md §7.2; ROADMAP Phase 3)
public struct SetWindow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @State private var session = OperationSession()
    /// The Log pane's visibility follows the last toolbar choice (persisted; visible by
    /// default — owner preference, 2026-06-11). Read once per window at creation.
    @State private var showOutput: Bool?
    /// Armed when the automatic post-process chain starts and `AutoCloseDocument` is on —
    /// the window closes once that extraction ends green. (doc-01 §5.1)
    @State private var closeWhenExtracted = false
    /// This window's claim on the set it opens and its place in the one-by-one multi-open
    /// queue (doc-01 §5.6): see `WindowOpenPlace`.
    @State private var placeSlot = WindowOpenPlace.Slot()
    /// Table selection — powers Edit ▸ Copy (file names) and Select Files with Problems.
    @State private var selection: Set<UUID> = []
    /// The "verify/repair finished" notification, one per pipeline.
    @State private var completionNotifier = CompletionNotifier()
    /// The other sets a folder-open found, waiting for the user's yes when there are more
    /// than `FolderSetScanner.windowsWithoutAsking` of them (v1.3).
    @State private var pendingOtherSets: PendingSets?
    /// The security scopes this window started for its route, given back when it closes.
    @State private var scopes = WindowScopes()
    /// The folder this window opened and the set it showed inside it (`openedSetPath`), as
    /// `<folder path>\0<set path>`, kept with the window's restored state so a restored
    /// folder window shows the same set. Empty when the window shows anything else.
    @SceneStorage("openedSetInFolder") private var restoredSetInFolder = ""

    let route: SessionRoute?
    public init(route: SessionRoute?) { self.route = route }

    /// A window showing `session` (the tests drive a window's session directly).
    init(route: SessionRoute?, session: OperationSession) {
        self.route = route
        _session = State(initialValue: session)
    }

    public var body: some View {
        if route?.mode == .createSet {
            createBody
        } else {
            verifyExtractBody
        }
    }

    /// A create window can be the app's ONLY window (DefaultPar = create), so it must host
    /// the Finder open-with handler too — claimed documents open proper verify/extract
    /// windows; a create window never ingests a .par2 itself. (Phase 7 review)
    private var createBody: some View {
        CreateSetView(
            session: session, kind: route?.createsPar1 == true ? .par1 : .par2,
            routeID: route?.id
        )
        .environment(model)
        // Cascades off another window, like a set window; its size is not the one new set
        // windows open at.
        .background(WindowFrameKeeper(remember: nil))
        // Closing the window cancels a create in progress, as it does a verify: a create
        // left running has no window, no Cancel and no notice.
        .onDisappear { windowClosed() }
        .background(
            // Never claims an open into itself: every opened URL gets its own window.
            OpenFilesClaimant(
                model: model, route: route, owner: place.owner, canClaim: { false },
                openFirst: { _ in }))
    }

    // The window's view is built in stages, each a property of its own. As one modifier
    // chain it took the compiler seconds to type-check, and the CI toolchain gave up on it.
    private var verifyExtractBody: some View {
        sessionEventHandlers
            .onDisappear { windowClosed() }
            .toolbar(id: "set-window") { windowToolbar }
            .background(
                OpenFilesClaimant(
                    model: model, route: route, owner: place.owner, canClaim: { canClaimOpen },
                    openFirst: { claimFirstOpen($0) }))
    }

    /// The header, file list, optional panes and status bar.
    private var windowContent: some View {
        VStack(spacing: 0) {
            if let set = session.parSet {
                SetHeader(set: set)
                Divider()
            } else if let format = session.checksumFormat, session.fileListKind == .checksumList {
                ChecksumHeader(
                    format: format, fileCount: session.checksumList?.entries.count ?? 0,
                    totalBytes: session.rosterBytes,
                    linesNotUnderstood: session.checksumList?.skippedLines ?? 0,
                    linkedFile: session.checksumOpenedLink == nil ? nil : session.anchorURL)
                Divider()
            }
            // The Log opens at its own height under a divider the user can drag; the file
            // list takes the rest and never starts shorter than four rows.
            LogSplit(
                showsLog: isOutputShown, lines: session.log,
                contentMinimum: LogSplitLayout.fileListMinimum, heightKey: "LogPaneHeight"
            ) {
                FileTable(
                    rows: session.rows, selection: $selection,
                    setFolder: session.fileListKind == .archive
                        ? nil : session.anchorURL?.deletingLastPathComponent(),
                    kind: session.fileListKind, log: session.note, placeholder: listPlaceholder)
            }

            if session.docStatus == .folderAccessNeeded, !session.isBusy {
                Divider()
                FolderAccessBanner(
                    folderName: session.anchorURL?.deletingLastPathComponent().lastPathComponent
                        ?? "this folder",
                    grant: grantFolderAccess)
            }

            if let defect = session.emptyFileDefect, !session.isBusy {
                Divider()
                UnreliableChecksumsBanner(
                    defect: defect,
                    makeNewSet: { openWindow(value: SessionRoute(mode: .createSet)) })
            }

            Divider()
            StatusBar(
                docStatus: session.docStatus,
                progress: session.progress,
                isBusy: session.isBusy,
                retryingPassword: session.lastError == .badPassword,
                declinedPrompt: session.passwordPromptDeclined,
                outcomeSequence: session.runEnded,
                detail: session.failureReason,
                idleText: idleStatusText,
                onCancel: {
                    // Cancelling a chained extraction means "keep this window" — a stale
                    // armed flag would close it after a LATER successful extraction.
                    closeWhenExtracted = false
                    session.cancel()
                }
            )
        }
        .frame(minWidth: 560, minHeight: 360)
    }

    /// What the status line says while the window waits (`IdleStatusText`).
    private var idleStatusText: String? {
        IdleStatusText.make(
            docStatus: session.docStatus, isBusy: session.isBusy,
            isWaitingForTurn: place.isWaitingForTurn,
            hasDocument: session.anchorURL != nil || session.parSet != nil,
            isArchive: isArchiveSession)
    }

    private func rememberWindowSize(_ size: CGSize) {
        model.settings.lastWindowWidth = size.width
        model.settings.lastWindowHeight = size.height
    }

    /// What the file list says while it is empty but the window has something open.
    private var listPlaceholder: EmptyListPlaceholder? {
        EmptyListPlaceholder.make(
            openedName: (session.anchorURL ?? session.openedURL)?.lastPathComponent,
            rowCount: session.rows.count, kind: session.fileListKind,
            docStatus: session.docStatus, isBusy: session.isBusy)
    }

    /// Window-level state: pane and settings sync, title, focused values, drops, the route.
    private var windowBasics: some View {
        windowContent
            .onAppear {
                // Read the persisted pane preference ONCE per window — toggling it in another
                // window must not collapse this one's pane mid-use.
                if showOutput == nil { showOutput = model.settings.showParOutput }
                // AutoDeletePnn runs inside the session at the end of a run (after a restore, or
                // after an extraction from this set's window), so it follows the live setting.
                session.trashesParFilesWhenDone = model.settings.autoDeleteParFiles
            }
            .onChange(of: model.settings.autoDeleteParFiles) { _, enabled in
                session.trashesParFilesWhenDone = enabled
            }
            // New windows open at the last-used window size, and a new window does not open
            // exactly on top of another (the system restores the frames of RESTORED windows
            // itself). (ROADMAP Phase 7 "window size persistence")
            .background(WindowFrameKeeper(remember: rememberWindowSize))
            .modifier(DocumentTitle(url: session.openedURL))
            .focusedSceneValue(\.activeSession, session)
            .focusedSceneValue(
                \.grantFolderAccessAction,
                session.docStatus == .folderAccessNeeded && !session.isBusy
                    ? GrantFolderAccessAction(grant: grantFolderAccess) : nil
            )
            .focusedSceneValue(
                \.fileTableActions,
                FileTableActions(selectAllNonOK: {
                    selection = Set(session.rows.filter(\.status.isNonOK).map(\.id))
                })
            )
            .dropDestination(for: URL.self) { urls, _ in
                // No silent interruption: a stray drag must not abort a running repair.
                guard !session.isBusy, !urls.isEmpty else { return false }
                openDropped(urls)
                return true
            }
            .task(id: route?.id) {
                autoRunFromRoute()
            }
    }

    /// The window's toolbar actions, for the menus: View ▸ Show Log and Operation ▸ Extract;
    /// and, while the window is empty, the File menu's opens into it.
    private var windowMenuValues: some View {
        windowBasics
            .focusedSceneValue(
                \.logPaneToggle, LogPaneToggle(isShown: isOutputShown, toggle: toggleLog)
            )
            .focusedSceneValue(\.extractAction, extractAction)
            .focusedSceneValue(\.emptyWindowOpener, emptyWindowOpener)
            .environment(
                \.openFromEmptyWindow,
                OpenFromEmptyWindowAction {
                    if let url = OpenSetPanel.present() { openUserInitiated(url) }
                })
    }

    /// Offered while the window is empty and untouched (`canClaimOpen`): the File menu opens
    /// into this window rather than beside it.
    private var emptyWindowOpener: EmptyWindowOpener? {
        guard canClaimOpen else { return nil }
        // Read while the view is installed, not later from the stored closure.
        let openWindow = openWindow
        let dismiss = dismiss
        return EmptyWindowOpener(
            open: { url, bookmark in openIntoEmptyWindow(url, bookmark: bookmark) },
            replace: { route in
                openWindow(value: route)
                dismiss()
            })
    }

    /// File ▸ Open… (or Open Recent, or Extract Archive…) into this empty window, as the
    /// toolbar's Open button does; into a window of its own if this one was taken meanwhile.
    private func openIntoEmptyWindow(_ url: URL, bookmark: Data?) {
        guard canClaimOpen, !place.isClosed else {
            openWindow(value: model.makeRoute(opening: url, bookmark: bookmark))
            return
        }
        var target = url
        if let bookmark, let resolved = try? ScopedAccess.resolve(bookmark) {
            scopes.hold(resolved.url, didStart: resolved.didStart)
            target = resolved.url
        }
        openUserInitiated(target)
    }

    /// What follows an open: the set a folder window took, further sets, the folder grant.
    private var folderOpenHandlers: some View {
        windowMenuValues
            .onChange(of: session.openedSetPath) { _, path in
                // Every open replaces it; an archive chained in later is no open, so the set stays.
                if let path, let folder = session.openedURL {
                    restoredSetInFolder = folder.standardizedFileURL.path + "\0" + path
                } else {
                    restoredSetInFolder = ""
                }
            }
            .onChange(of: session.otherSetsFound) { _, _ in
                // A folder-open found more sets than the one this window took: each opens in a
                // window of its own, queued behind this one. Many windows need a yes first.
                guard let folder = session.openedURL, !session.otherSets.isEmpty else { return }
                let found = PendingSets(folder: folder, anchors: session.otherSets)
                if found.anchors.count + 1 > FolderSetScanner.windowsWithoutAsking {
                    pendingOtherSets = found
                } else {
                    openOtherSets(found)
                }
            }
            .alert(
                otherSetsQuestion, isPresented: isAskingAboutOtherSets, presenting: pendingOtherSets
            ) { found in
                Button("Open \(found.anchors.count) More Windows") { openOtherSets(found) }
                Button("Don’t Open", role: .cancel) {}
            } message: { found in
                Text(
                    "“\(found.folder.lastPathComponent)” holds \(found.anchors.count + 1) PAR sets. This window shows the first; each of the others would open in its own window."
                )
            }
            .onChange(of: session.awaitingFolderGrant) { _, awaiting in
                guard awaiting else { return }
                presentFolderGrant()
            }
    }

    /// Reactions to the session's run: notices, password retry, post-processing, the queue.
    private var sessionEventHandlers: some View {
        folderOpenHandlers
            .onChange(of: session.docStatus) { _, status in
                // Unattended operation reports terminal failures as notifications — the run
                // already avoided dialogs (declined passwords, keep-both conflicts). (doc-01 §5.1)
                if model.settings.unattendedOperation, status.isFailureEndState {
                    ExtractionNotifier.shared.notifyFailure(
                        documentName: session.openedURL?.lastPathComponent ?? "this set",
                        status: DocStatus.line(status.label, detail: session.failureReason))
                }
                if status.isFailureEndState {
                    closeWhenExtracted = false
                }
                // Notify only on the green end state — a partial/failed extraction may still
                // place output, and a success notification for it would be a lie.
                guard status == .extractedSuccessfully, let placed = session.placedURL else {
                    return
                }
                ExtractionNotifier.shared.notifyExtractionFinished(of: placed)
                // AutoCloseDocument: the automatic post-process chain just finished green —
                // the document's work is done. (doc-01 §5.1)
                if closeWhenExtracted {
                    closeWhenExtracted = false
                    dismiss()
                }
            }
            .onChange(of: session.lastError) { _, error in
                // An engine-reported cancel (destination-conflict Cancel, declined prompts)
                // disarms auto-close like the status-bar Cancel does. NOT keyed on docStatus ==
                // .waitingToStart — the chained run itself passes through that state right after
                // the flag is armed. (Phase 7 review)
                if error == .cancelled { closeWhenExtracted = false }
                // Wrong password → re-prompt and re-run (the prompt-once cache lives per run).
                // A declined prompt (.passwordNeeded) deliberately does NOT loop.
                guard error == .badPassword, !session.isBusy else { return }
                startExtraction(retryAfterFailure: true)
            }
            .onChange(of: session.postProcessReady) { _, generation in
                postProcessReady(generation)
            }
            .onChange(of: session.runEnded) { _, _ in
                completionNotifier.runEnded(session, settings: model.settings)
                settleAfterRun()
            }
    }

    /// A verify/repair just ended green: chain into the first matching rule — the hands-off
    /// MacPAR/SABnzbd pipeline. AutoDeletePnn has already run inside the session if this was
    /// a restore. (ROADMAP Phase 5; Phase 7 prefs)
    private func postProcessReady(_ generation: Int) {
        guard generation > 0 else { return }
        // Decided once this returns, destination panel and all: the queue may settle now.
        defer {
            place.postProcessDecided(generation)
            settleAfterRun()
        }
        guard model.settings.autoPostProcess else {
            completionNotifier.postProcessResolved(
                session, chainedIntoExtraction: false, settings: model.settings)
            return
        }
        let outcome = PostProcessor.apply(session: session, model: model, manual: false)
        // A chained extraction's own notification stands for the whole pipeline.
        completionNotifier.postProcessResolved(
            session, chainedIntoExtraction: outcome == .chained, settings: model.settings)
        if model.settings.autoCloseAfterPostProcess {
            switch outcome {
            case .opened: dismiss()
            case .chained: closeWhenExtracted = true
            case .none: break
            }
        }
    }

    /// Settles the multi-open ticket and the open claim one runloop tick after a run ended: a
    /// post-process chain or a wrong-password retry fired by this same event has set the
    /// session busy again by then, and the queue keeps waiting. Settling twice is harmless.
    private func settleAfterRun() {
        let place = place
        let session = session
        Task { @MainActor in place.settleIfDone(after: session) }
    }

    /// This window's claim and queue place (`WindowOpenPlace`), owned by its route's id.
    private var place: WindowOpenPlace {
        placeSlot.place(owner: route?.id, openingSets: model.openingSets, queue: model.openQueue)
    }

    private var otherSetsQuestion: String {
        let count = (pendingOtherSets?.anchors.count ?? 0) + 1
        return "Open \(count) PAR Sets?"
    }

    private var isAskingAboutOtherSets: Binding<Bool> {
        Binding(
            get: { pendingOtherSets != nil },
            set: { asking in if !asking { pendingOtherSets = nil } })
    }

    /// The window's toolbar. It has an id, so it can be customized and shown as icons and
    /// text; the principal action (Verify, Repair or Extract) shows its title either way.
    @ToolbarContentBuilder private var windowToolbar: some CustomizableToolbarContent {
        ToolbarItem(id: "open", placement: .primaryAction) {
            Button {
                if let url = OpenSetPanel.present() { openUserInitiated(url) }
            } label: {
                Label("Open", systemImage: "folder")
            }
            .help("Open a .par2 / .par file, an .sfv / .md5 file, or a folder containing a set")
            .disabled(session.isBusy)
        }

        ToolbarItem(id: "log", placement: .primaryAction) {
            Button {
                toggleLog()
            } label: {
                Label(ParOutputPane.name, systemImage: "text.alignleft")
            }
            .help(LogPaneTitles.toggle(isShown: isOutputShown))
        }

        ToolbarItem(id: "principal", placement: .primaryAction) {
            principalAction
                .labelStyle(.titleAndIcon)
        }
    }

    /// The window's main action, named in the toolbar: Extract in an archive window, Repair
    /// when a verify found damage it did not repair, Verify otherwise.
    @ViewBuilder private var principalAction: some View {
        if isArchiveSession {
            Button {
                extractAction?.perform()
            } label: {
                Label("Extract", systemImage: "archivebox")
            }
            .disabled(extractAction?.isEnabled != true)
            .help("Extract the open archive")
        } else if session.docStatus == .repairNeeded, session.emptyFileDefect == nil {
            Button {
                session.requestVerify(using: model.par2Engine, autoRepair: true)
            } label: {
                Label("Repair", systemImage: "bandage")
            }
            .disabled(session.isBusy)
            .help("Repair the damaged files using the available recovery data")
        } else {
            // A set with the empty-file checksum defect gets a verify-only button:
            // its damage report is an artifact of its own checksums, so repairing
            // would overwrite intact files. (`Par2EmptyFileDefect`)
            // A checksum file (SFV, MD5) verifies only: there is nothing to repair with.
            let isChecksumFile = session.checksumFormat != nil
            let repairs =
                model.settings.autoRepair && session.emptyFileDefect == nil
                && !isChecksumFile
            Button {
                session.requestVerify(using: model.par2Engine, autoRepair: repairs)
            } label: {
                Label("Verify", systemImage: "checkmark.shield")
            }
            .disabled(session.isBusy || session.anchorURL == nil)
            .help(
                isChecksumFile
                    ? "Check the files against the checksum file"
                    : repairs
                        ? "Verify the open set (repairs automatically if damage is found)"
                        : "Verify the open set")
        }
    }

    /// Closing the document cancels its operation (the original's behavior) and frees the quit
    /// gate; the engine unwinds cooperatively in the background. A queued or active ticket is
    /// released so the next window can proceed, and the route's scopes are given back once
    /// nothing this window started still runs.
    ///
    /// A method of its own, not a closure in `body`: inline, the scope hand-back made the
    /// body's modifier chain too slow to type-check on the CI toolchain.
    private func windowClosed() {
        session.cancel()
        // Also cancels a drop still being planned, so nothing opens for a closed window.
        place.close()
        let scopes = scopes
        let session = session
        if session.isFinishingAfterCancel {
            // A create the Cancel may have come too late for: it ends cancelled or created,
            // and with no window left to show which, the notification says so.
            let settings = model.settings
            Task {
                await session.untilIdle()
                CompletionNotifier().runEnded(session, settings: settings)
            }
        }
        let release: @MainActor @Sendable () async -> Void = {
            await scopes.release(after: session)
        }
        Task(operation: release)
    }

    /// Whether this window may take a Finder-opened URL into itself: it was opened empty (no
    /// route payload), shows nothing, runs nothing, and has not already claimed a URL.
    private var canClaimOpen: Bool {
        route?.anchorBookmark == nil && route?.folderBookmark == nil && place.waitingURL == nil
            && session.parSet == nil && session.anchorURL == nil && !session.isBusy
    }

    /// A pristine window claiming the first Finder-opened URL takes a queue ticket like any
    /// other fresh auto-run — otherwise file 1 (claimed) and file 2 (fresh window) of a
    /// multi-open would run their pipelines concurrently under one-by-one mode.
    /// (doc-01 §5.6; Phase 7 review)
    private func claimFirstOpen(_ url: URL) {
        let session = session
        place.takeFirstOpen(
            url, simultaneous: model.settings.simultaneousProcessing,
            // Taken over while the claim waited its turn: the URL gets its own window rather
            // than being dropped.
            isFree: { session.parSet == nil && session.anchorURL == nil && !session.isBusy },
            open: { performOpen($0) }, handOff: { openClaimedElsewhere($0) })
    }

    /// The window's pane state overrides the persisted default once the user toggles it.
    private var isOutputShown: Bool { showOutput ?? model.settings.showParOutput }

    /// Shows or hides this window's Log pane; new windows open with the last choice.
    private func toggleLog() {
        let next = !isOutputShown
        showOutput = next
        model.settings.showParOutput = next
    }

    /// The toolbar's Extract button and Operation ▸ Extract: extract the open archive again.
    /// Nil in a window that shows no archive.
    private var extractAction: WindowCommandAction? {
        guard isArchiveSession else { return nil }
        return WindowCommandAction(
            isEnabled: !session.isBusy && session.anchorURL != nil, run: { startExtraction() })
    }

    /// Whether this window is currently showing an archive extraction. The session's anchor
    /// wins over the route mode: window content can change after creation (a PAR set opened
    /// into a Cmd-U window must get Verify/Repair back, and vice versa). Reads the session's
    /// CACHED flag — this runs in the view body, and the .001/SFX forms sniff file bytes.
    private var isArchiveSession: Bool {
        if session.anchorURL != nil { return session.anchorIsArchive }
        return route?.mode == .extractArchive
    }

    /// A user-initiated open (drop, Open button, Cmd-O window): archives (.rar/.zip/.7z) go to
    /// the extraction flow; PAR files parse, then auto-verify — the MacPAR open → verify →
    /// repair loop.
    private func openUserInitiated(_ url: URL) {
        guard !place.isClosed else { return }
        // The user took this window over — withdraw any queued auto-run so it can never
        // fire later and cancel this run, and drop a stale auto-close from prior content.
        // (Phase 7 review) A Finder-opened URL still waiting for this window moves to a
        // window of its own.
        if let waiting = place.takeOver(with: url) {
            openClaimedElsewhere(waiting)
        }
        closeWhenExtracted = false
        performOpen(url)
    }

    /// Items dropped on the window. One item opens here, as it always has. Several are
    /// planned as a whole (`DropPlan`, folders scanned off the main thread), then checked
    /// against the sets other windows hold (`DropOpening`): each set once, one question when
    /// they would open many windows, a reason when there are too many. The first that opens
    /// goes into this window when it is free, every other one into a window of its own, as
    /// opening them from Finder would.
    ///
    /// Each dropped item is bookmarked the moment the drop arrives (`DropGrants`): its access
    /// is not certain to last through the scan and the question. The planning is the window's
    /// own work, cancelled if the window closes.
    private func openDropped(_ urls: [URL]) {
        guard urls.count > 1 else {
            if let url = urls.first { openUserInitiated(url) }
            return
        }
        guard urls.count <= FinderServiceRouting.maxItems else {
            // After the drop has finished: an alert inside the drop handler holds the drag.
            let refusal = DropPlan.Refusal.tooManyItems(urls.count)
            Task { @MainActor in DropQuestions.refuse(refusal) }
            return
        }
        let grants = DropGrants(urls)
        let includingSubfolders = model.settings.scanSubfoldersForSets
        let task = Task { @MainActor in
            defer { grants.end() }
            let result = await Task.detached {
                DropPlan.make(urls, includingSubfolders: includingSubfolders)
            }.value
            guard !Task.isCancelled else { return }
            openDropPlan(result, grants: grants)
        }
        place.track(task)
    }

    private func openDropPlan(_ result: Result<DropPlan, DropPlan.Refusal>, grants: DropGrants) {
        guard !place.isClosed else { return }
        let plan: DropPlan
        switch result {
        case .failure(let refusal):
            DropQuestions.refuse(refusal)
            return
        case .success(let planned): plan = planned
        }
        let model = model
        let opening = DropOpening.make(
            plan, openingSets: model.openingSets, windowIsFree: !session.isBusy,
            makeRoute: { Self.route(for: $0, model: model, grants: grants) })
        model.openingSets.bringForward(opening.heldBy)
        guard opening.windowCount > 0 else { return }
        // The question is modal, and a run may start in the meantime, or the window close.
        guard !opening.needsConfirmation || DropQuestions.confirm(opening), !place.isClosed
        else { return }
        if let here = opening.here {
            if session.isBusy {
                if let route = Self.route(for: here, model: model, grants: grants) {
                    openElsewhere(DropOpening.Opening(item: here, route: route))
                }
            } else {
                switch here {
                case .open(let url):
                    holdDropScope(of: url, grants: grants)
                    openUserInitiated(url)
                case .set(let found):
                    holdDropScope(of: found.folder, grants: grants)
                    openSetHere(found)
                }
            }
        }
        for item in opening.elsewhere { openElsewhere(item) }
    }

    /// A window of its own for a drop item, claiming the item's set first.
    private func openElsewhere(_ opening: DropOpening.Opening) {
        model.openingSets.claim(opening.item.claimURL, owner: opening.route.id)
        openWindow(value: opening.route)
    }

    /// The route for a drop item's own window, from the bookmark minted when it was dropped.
    private static func route(
        for item: DropPlan.Item, model: AppModel, grants: DropGrants
    ) -> SessionRoute? {
        switch item {
        case .open(let url):
            return model.makeRoute(opening: url, bookmark: grants.bookmark(for: url))
        case .set(let found):
            return model.makeRoute(
                openingSet: found.anchor, inFolder: found.folder,
                folderBookmark: grants.bookmark(for: found.folder))
        }
    }

    /// The item this window opens keeps its drop-time access for as long as the window lives.
    private func holdDropScope(of url: URL, grants: DropGrants) {
        guard let bookmark = grants.bookmark(for: url),
            let resolved = try? ScopedAccess.resolve(bookmark)
        else { return }
        scopes.hold(resolved.url, didStart: resolved.didStart)
    }

    /// One of a dropped folder's sets, opened here: the folder is what the window opens (the
    /// drop's access to it covers the set), and the set is the one the plan found.
    private func openSetHere(_ found: FolderOpenPlan.FoundSet) {
        if let waiting = place.takeOver(with: found.anchor) {
            openClaimedElsewhere(waiting)
        }
        closeWhenExtracted = false
        session.open(
            found.folder, anchor: found.anchor, thenVerifyUsing: model.par2Engine,
            autoRepair: model.settings.autoRepair)
    }

    /// A Finder-opened URL this window claimed but can no longer take gets a window of its
    /// own, which inherits the claim on its set.
    private func openClaimedElsewhere(_ url: URL) {
        let route = model.makeRoute(opening: url)
        model.openingSets.claim(url, owner: route.id)
        openWindow(value: route)
    }

    /// The open body shared by user opens and the queued claimant path (which must keep its
    /// ticket, settling it only on a failure exit). What it opens goes on File ▸ Open Recent.
    private func performOpen(_ url: URL) {
        model.recents.record(url)
        let isDirectory =
            (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        if !isDirectory, let extractor = model.extractor(forArchiveAt: url) {
            session.stageArchive(url)
            guard ensureFolderGrant() else { return }  // declined: runEnded settles the queue
            guard let run = ExtractionRunSupport.makeRun(model: model) else {
                // Cancelled destination panel: nothing will run — release the queue.
                place.release()
                return
            }
            session.requestExtract(
                using: extractor, options: run.options,
                password: run.password, conflicts: run.conflicts)
        } else {
            session.open(
                url, thenVerifyUsing: model.par2Engine, autoRepair: model.settings.autoRepair,
                includingSubfolders: model.settings.scanSubfoldersForSets,
                reportsOtherSets: true)
        }
    }

    /// Opens a window for each of the other sets a folder-open found. Each route carries the
    /// folder's grant and its own set, so one grant covers every set in the tree; the windows
    /// take the one-by-one queue behind this one like any multi-open. (v1.3)
    private func openOtherSets(_ found: PendingSets) {
        pendingOtherSets = nil
        for anchor in found.anchors {
            if let route = model.makeRoute(openingSet: anchor, inFolder: found.folder) {
                openWindow(value: route)
            }
        }
    }

    /// Starts (or restarts) extraction of the opened archive. (ROADMAP Phase 4)
    private func startExtraction(retryAfterFailure: Bool = false) {
        guard let anchor = session.anchorURL,
            let extractor = model.extractor(forArchiveAt: anchor),
            ensureFolderGrant(),
            let run = ExtractionRunSupport.makeRun(
                model: model, retryAfterFailure: retryAfterFailure)
        else {
            // A wrong-password retry that never started is the run's end after all.
            if retryAfterFailure { session.abandonPasswordRetry() }
            return
        }
        session.requestExtract(
            using: extractor, options: run.options,
            password: run.password,
            conflicts: run.conflicts,
            // A wrong-password retry is a continuation of the same operation — keep the log
            // (including a chained post-process's verify history). (Phase 5 review)
            preservingHistory: retryAfterFailure)
    }

    /// Windows arriving with a route (Cmd-O, Cmd-U, Finder open, dock drop — or system
    /// restoration). Only routes minted THIS launch auto-run; a restored window re-opens its
    /// content read-only and waits for consent. (ROADMAP Phase 3 exit criterion)
    private func autoRunFromRoute() {
        guard let route, session.parSet == nil, session.anchorURL == nil, !session.isBusy
        else { return }
        guard let bookmark = route.anchorBookmark ?? route.folderBookmark else {
            // No bookmark could be made for what was opened: nothing will run here, and a
            // claim kept on its set would leave every later open of that set out.
            place.release()
            return
        }
        let isFresh = model.consumeFreshness(of: route.id)
        // A restored folder window — one a folder-open fanned out, or a folder opened plainly:
        // reopen the set it showed, or what the folder holds now when that set is gone. Before
        // the set's own bookmark is required, since after a clean-up it no longer resolves.
        if !isFresh, route.mode == .verifyRepair, reopenRestoredFolder(route) { return }
        // One of the sets a folder-open found: the folder is what the window opens (its grant
        // covers the set), and the set's own file says which one. Resolved first, so the
        // set's bookmark resolves inside the folder's scope. (v1.3)
        let setInFolder = setInFolder(of: route)
        if let setInFolder {
            scopes.hold(setInFolder.folder, didStart: setInFolder.folderScopeStarted)
        }
        let fromFolder = setInFolder.map { (url: $0.anchor, isStale: false, didStart: false) }
        let fromBookmark = fromFolder == nil ? (try? ScopedAccess.resolve(bookmark)) : nil
        if let fromBookmark { scopes.hold(fromBookmark.url, didStart: fromBookmark.didStart) }
        guard let resolved = fromFolder ?? fromBookmark else {
            if route.anchorBookmark != nil || route.folderBookmark != nil {
                session.reportOpenFailure(
                    "The set this window was showing can no longer be found (moved or deleted)."
                )
            }
            place.release()
            return
        }
        guard route.mode == .extractArchive || route.mode == .verifyRepair else {
            place.release()
            return
        }
        if isFresh {
            // One-by-one multi-open (doc-01 §5.6): a fresh auto-run waits its turn unless
            // SimultaneousProcessing is on. Restored windows parse read-only and never queue.
            let url = resolved.url
            let mode = route.mode
            let autoRepair = route.autoRepair
            if let setInFolder {
                if model.settings.simultaneousProcessing {
                    session.open(
                        setInFolder.folder, anchor: setInFolder.anchor,
                        thenVerifyUsing: model.par2Engine, autoRepair: autoRepair)
                } else {
                    place.enqueue {
                        guard session.parSet == nil, session.anchorURL == nil, !session.isBusy
                        else {
                            place.withdraw()
                            return
                        }
                        session.open(
                            setInFolder.folder, anchor: setInFolder.anchor,
                            thenVerifyUsing: model.par2Engine, autoRepair: autoRepair)
                    }
                }
                return
            }
            if model.settings.simultaneousProcessing {
                startFreshRun(url, mode: mode, autoRepair: autoRepair)
            } else {
                // Kept while queued so closing the window withdraws the auto-run (an unheld
                // ticket would fire later against the closed window's session).
                place.enqueue {
                    // Re-check at FIRE time: the window sat idle while queued, and the user
                    // may have dropped/opened something into it — the delayed auto-run must
                    // not cancel that work, nor drop its claim. (Phase 7 review)
                    guard session.parSet == nil, session.anchorURL == nil, !session.isBusy
                    else {
                        place.withdraw()
                        return
                    }
                    startFreshRun(url, mode: mode, autoRepair: autoRepair)
                }
            }
            return
        }
        if route.mode == .extractArchive {
            // Restored extraction window: never re-extract without consent (the Extract
            // button re-runs it). Surface what the window was showing.
            if model.extractor(forArchiveAt: resolved.url) != nil {
                session.noteRestoredArchive(resolved.url)
            }
        } else {
            // The resolved grant stays active for the window's lifetime; the session
            // re-bookmarks for its own engine runs. Restored windows parse only, never
            // auto-repair, and never fan out into more windows. (Folders were reopened above.)
            session.open(resolved.url)
        }
    }

    /// The fresh-route auto-run body — called directly (simultaneous) or when the multi-open
    /// queue reaches this window's ticket.
    private func startFreshRun(_ url: URL, mode: SessionRoute.Mode, autoRepair: Bool) {
        model.recents.record(url)
        if mode == .extractArchive {
            guard let extractor = model.extractor(forArchiveAt: url) else {
                place.release()
                return
            }
            session.stageArchive(url)
            // The one-time folder grant comes BEFORE the destination panel — see
            // `stageArchive`. A decline bumps runEnded, which settles the queue ticket.
            guard ensureFolderGrant() else { return }
            guard let run = ExtractionRunSupport.makeRun(model: model) else {
                // Cancelled destination panel: no run starts and no runEnded will ever
                // arrive — the queue must be released here or every window behind this
                // one waits forever. (Phase 7 review)
                session.noteRestoredArchive(url)
                place.release()
                return
            }
            session.requestExtract(
                using: extractor, options: run.options,
                password: run.password, conflicts: run.conflicts)
        } else {
            session.open(
                url, thenVerifyUsing: model.par2Engine, autoRepair: autoRepair,
                includingSubfolders: model.settings.scanSubfoldersForSets,
                reportsOtherSets: true, openedThroughLink: route?.openedLinkPath)
        }
    }

    /// Reopens a restored window whose route holds a folder, parse only: the set its route
    /// names (a fanned-out window) or the set it saved (`restoredSetInFolder`), falling back to
    /// what the folder holds now. False when the route holds no folder that still resolves.
    private func reopenRestoredFolder(_ route: SessionRoute) -> Bool {
        guard let folderBookmark = route.folderBookmark,
            let folder = try? ScopedAccess.resolve(folderBookmark)
        else { return false }
        guard FinderServiceRouting.isDirectory(folder.url) else {
            if folder.didStart { folder.url.stopAccessingSecurityScopedResource() }
            return false
        }
        scopes.hold(folder.url, didStart: folder.didStart)
        var anchor: URL?
        if let anchorBookmark = route.anchorBookmark,
            let resolved = try? ScopedAccess.resolve(anchorBookmark)
        {
            // The folder's scope covers the set; its own is not kept.
            if resolved.didStart { resolved.url.stopAccessingSecurityScopedResource() }
            anchor = resolved.url
        } else if route.anchorBookmark == nil {
            let saved = restoredSetInFolder.split(
                separator: "\0", maxSplits: 1, omittingEmptySubsequences: false)
            if saved.count == 2, String(saved[0]) == folder.url.standardizedFileURL.path,
                !saved[1].isEmpty
            {
                anchor = folder.url.appendingPathComponent(String(saved[1]))
            }
        }
        session.reopen(
            folder: folder.url, anchor: anchor,
            includingSubfolders: model.settings.scanSubfoldersForSets)
        return true
    }

    /// The folder and the set inside it when the route is one a folder-open fanned out
    /// (both bookmarks, the folder's resolving to a folder); nil for every other route. The
    /// set's bookmark resolves inside the folder's scope, which stays open for the window.
    private func setInFolder(
        of route: SessionRoute
    ) -> (folder: URL, anchor: URL, folderScopeStarted: Bool)? {
        route.resolveSetInFolder()
    }

    /// The one-time powerbox grant. Re-checks first (another window may have granted the same
    /// folder while this prompt was queued) and verifies the chosen folder actually covers the
    /// set — persisting a wrong grant would re-prompt forever while verifies run doomed.
    private func presentFolderGrant() {
        guard session.anchorURL != nil else {
            session.folderGrantDeclined()
            return
        }
        guard session.needsFolderGrant else {
            session.folderGrantResolved(using: model.par2Engine)
            return
        }
        if runGrantPanel() {
            session.folderGrantResolved(using: model.par2Engine)
        } else {
            session.folderGrantDeclined()
        }
    }

    /// Synchronous grant-first check for archive opens: true when the session already has
    /// (or just obtained) folder access; false after a decline, which the session has
    /// already recorded (`.folderAccessNeeded`, runEnded bumped).
    private func ensureFolderGrant() -> Bool {
        guard session.needsFolderGrant else {
            session.folderGrantSatisfied()
            return true
        }
        if runGrantPanel() {
            session.folderGrantSatisfied()
            return true
        }
        session.folderGrantDeclined()
        return false
    }

    /// Shows the folder-grant panel for the anchor's folder and persists an accepted grant.
    /// Returns false when the user cancelled or picked a folder that does not cover the set.
    ///
    /// Shown even under unattended operation: the grant is a ONE-TIME capability prompt
    /// (remembered across launches; a parent folder covers everything inside it), not a
    /// per-run dialog, and no automation can proceed without it. Suppressing it left
    /// unattended users staring at a waiting status line with a picker that never came
    /// (r/macapps report, 2026-07). A decline under unattended mode is still surfaced as a
    /// notification, since the window may not be in front.
    private func runGrantPanel() -> Bool {
        guard let anchor = session.anchorURL else { return false }
        let setFolder = anchor.deletingLastPathComponent().standardizedFileURL
        let granted = FolderGrantPanel.present(suggestedFolder: setFolder)
        defer {
            if granted == nil, model.settings.unattendedOperation {
                ExtractionNotifier.shared.notifyFailure(
                    documentName: session.openedURL?.lastPathComponent ?? "this set",
                    status:
                        "Folder access not granted — open the window and click Grant Folder Access…"
                )
            }
        }
        guard let granted else { return false }
        let grantedPath = granted.standardizedFileURL.path
        let coversSet =
            setFolder.path == grantedPath
            || setFolder.path.hasPrefix(
                grantedPath.hasSuffix("/") ? grantedPath : grantedPath + "/")
        guard coversSet else {
            session.reportOpenFailure(
                "The granted folder does not contain this set — choose \(setFolder.lastPathComponent) (or a parent folder) and try again."
            )
            return false
        }
        FolderAccessStore.remember(granted)
        return true
    }

    /// The banner / File-menu action after a declined grant: re-run whatever the window
    /// was about to do, as it was asked for (a Verify Only stays one), which routes back
    /// through the grant flow.
    private func grantFolderAccess() {
        guard !session.isBusy, session.anchorURL != nil else { return }
        if isArchiveSession {
            startExtraction()
        } else {
            session.requestDeclinedVerify(
                using: model.par2Engine, autoRepair: model.settings.autoRepair)
        }
    }
}

/// The title of a verify or extract window: the name of what it has open — the file, or the
/// folder for a folder open — so several open sets can be told apart in the Window menu, the
/// tab bar and Mission Control. Create windows title themselves (`CreateSetView`).
enum WindowTitle {
    static let empty = "ModernPAR"

    static func make(opened: URL?) -> String {
        guard let name = opened?.lastPathComponent, !name.isEmpty else { return empty }
        return name
    }
}

/// Titles the window after what it has open and, when something is, gives the title bar the
/// document's proxy icon and path menu.
private struct DocumentTitle: ViewModifier {
    let url: URL?

    func body(content: Content) -> some View {
        content
            .navigationTitle(WindowTitle.make(opened: url))
            // In a background view, so the window's content keeps its identity when a set
            // opens and the proxy appears.
            .background { DocumentProxy(url: url) }
    }
}

private struct DocumentProxy: View {
    let url: URL?

    var body: some View {
        if let url {
            Color.clear.navigationDocument(url)
        } else {
            Color.clear
        }
    }
}

/// When a window's place in the one-by-one queue (and its open claim) may be given up after
/// a run ended. Not while it runs or waits for a folder grant, and not while the post-process
/// decision for a green verify is still being made: that decision can show the destination
/// panel modally, and a check scheduled by the run's end runs during a modal session. Settled
/// early, the next window would start its run before this one's extraction.
enum QueueSettlement {
    static func mayRelease(
        isBusy: Bool, awaitingFolderGrant: Bool, postProcessReady: Int, postProcessDecided: Int
    ) -> Bool {
        !isBusy && !awaitingFolderGrant && postProcessDecided >= postProcessReady
    }
}

/// Registers this window with `OpenFilesBroker` for as long as it is on screen. The most
/// recently appeared live window receives Finder open-with / dock-drop URLs and Finder
/// service requests; a pristine window claims the first opened URL itself, so a cold launch
/// via double-click doesn't leave an extra empty window behind. A closed window unregisters,
/// so it can never claim an open or open windows from a dead scene.
struct OpenFilesClaimant: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss
    @State private var token: OpenFilesRouter.Token?
    let model: AppModel
    let route: SessionRoute?
    /// The window's identity in `OpeningSets` (`WindowOpenPlace.owner`).
    let owner: UUID
    /// Whether the window can take an opened URL into itself right now (evaluated per
    /// delivery, so a claim made by the previous delivery is seen).
    let canClaim: () -> Bool
    /// Routes a claimed URL the same way the window's own opens do (PAR vs archive).
    let openFirst: (URL) -> Void

    /// The window this claimant is in, for bringing it forward.
    @State private var window = WindowReference()

    var body: some View {
        WindowReader(reference: window)
            .onAppear {
                let window = window
                model.openingSets.register(owner: owner) { window.bringForward() }
                // Read the window actions here, while the view is installed, rather than from
                // the stored closure later, outside any view update.
                let windowActions = WindowActions(open: openWindow, dismiss: dismiss)
                if let token { OpenFilesBroker.unregister(token) }
                token = OpenFilesBroker.register(
                    OpenFilesRouter.Claimant(
                        open: { handleOpen($0, windowActions) },
                        create: { handleCreate($0, windowActions) },
                        openPlan: { openPlanned($0, $1, windowActions) }))
            }
            .onDisappear {
                if let token { OpenFilesBroker.unregister(token) }
                token = nil
                model.openingSets.unregister(owner: owner)
            }
    }

    private struct WindowActions {
        let open: OpenWindowAction
        let dismiss: DismissAction
    }

    private func handleOpen(_ urls: [URL], _ actions: WindowActions) {
        let sequencer = model.folderOpens
        guard urls.contains(where: FinderServiceRouting.isDirectory) || !sequencer.isIdle else {
            openPlainly(urls, actions)
            return
        }
        // Folders: scan them all first (off the main thread), so the sets of the whole action
        // are counted, asked about once, and each opened once. An action that arrives while
        // another is still scanning waits for it, and is applied through whichever window is
        // live by then — this one may have closed. (v1.3)
        let includingSubfolders = model.settings.scanSubfoldersForSets
        sequencer.enqueue(
            urls,
            plan: { urls in
                await Task.detached {
                    FolderOpenPlan.make(urls, includingSubfolders: includingSubfolders)
                }.value
            },
            apply: { plan, turn in
                await OpenFilesBroker.shared.currentClaimant().openPlan(plan, turn)
            })
    }

    /// Opens one planned action through this window.
    private func openPlanned(
        _ plan: FolderOpenPlan, _ turn: FolderOpenSequencer.Turn, _ actions: WindowActions
    ) -> Bool {
        openPlainly(plan.plainOpens, actions)
        // Sets a window already holds open nothing: that window comes forward, and the
        // question counts only what opens. Every window opened claims its set.
        var plan = plan
        let sorted = model.openingSets.sort(plan.sets.map(\.anchor))
        model.openingSets.bringForward(sorted.heldBy)
        let admitted = Set(sorted.admitted.map(\.standardizedFileURL.path))
        plan.sets.removeAll { !admitted.contains($0.anchor.standardizedFileURL.path) }
        var openedSets = false
        if !plan.sets.isEmpty, !plan.needsConfirmation || confirm(plan) {
            for found in plan.sets {
                if let route = model.makeRoute(openingSet: found.anchor, inFolder: found.folder) {
                    model.openingSets.claim(found.anchor, owner: route.id)
                    actions.open(value: route)
                }
            }
            openedSets = true
        }
        // A pristine window that took nothing closes, as for a Finder create — once no
        // action is queued behind this one.
        if turn.isLast, openedSets || turn.earlierOpenedSets, canClaim() { actions.dismiss() }
        return openedSets
    }

    /// Opens each item as it always has, the first into this window when it is pristine —
    /// but each set once: several files of one set open one window, and a set a window is
    /// already opening or working on is left out (`OpeningSets`).
    private func openPlainly(_ urls: [URL], _ actions: WindowActions) {
        let sorted = model.openingSets.sort(urls)
        // An item left out because a window already has its set brings that window forward.
        model.openingSets.bringForward(sorted.heldBy)
        var remaining = sorted.admitted[...]
        if canClaim(), let first = remaining.popFirst() {
            openFirst(first)
        }
        for url in remaining {
            let route = model.makeRoute(opening: url)
            model.openingSets.claim(url, owner: route.id)
            actions.open(value: route)
        }
    }

    /// The one question for an action with many sets (or a scan that stopped early).
    private func confirm(_ plan: FolderOpenPlan) -> Bool {
        let alert = NSAlert()
        alert.messageText = plan.question.title
        alert.informativeText = plan.question.message
        let count = plan.sets.count
        alert.addButton(withTitle: "Open \(count.formatted()) \(count == 1 ? "Window" : "Windows")")
        alert.addButton(withTitle: "Don’t Open")
        // The open came from Finder or the Dock, so the app may be behind them: bring it
        // forward for the question, or it waits unseen.
        AppActivation.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Finder service "Create PAR2 Set": a create window decides itself whether it can take
    /// the files (`CreateSourcesInbox`); any other window opens a new create window — and a
    /// pristine one closes, so a cold launch by the service leaves only the create window
    /// behind. A window holding a claimed open is not pristine and stays. (GitHub issue #1)
    private func handleCreate(_ urls: [URL], _ actions: WindowActions) {
        if route?.mode == .createSet, let id = route?.id, model.openCreateWindowIDs.contains(id) {
            model.stageCreateSources(urls, for: id)
            return
        }
        actions.open(value: model.makeCreateRoute(staging: urls))
        if canClaim() { actions.dismiss() }
    }
}

/// The drop's question and its refusal, as alerts.
@MainActor
enum DropQuestions {
    /// The one question for a drop that would open many windows.
    static func confirm(_ opening: DropOpening) -> Bool {
        let alert = NSAlert()
        alert.messageText = opening.question.title
        alert.informativeText = opening.question.message
        let count = opening.windowCount
        alert.addButton(withTitle: "Open \(count.formatted()) \(count == 1 ? "Window" : "Windows")")
        alert.addButton(withTitle: "Don’t Open")
        // The window may be behind another app's: bring the app forward, or the question
        // waits unseen while the app is blocked.
        AppActivation.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Why a drop opened nothing.
    static func refuse(_ refusal: DropPlan.Refusal) {
        let alert = NSAlert()
        alert.messageText = "Too Many Items"
        alert.informativeText = refusal.message
        AppActivation.activate()
        alert.runModal()
    }
}

/// Bookmarks for the items of one drop, made the moment it arrived, with their scopes started
/// until the drop has been opened (`end`): a dropped item's access is not certain to last
/// through a folder scan and a question.
@MainActor
final class DropGrants {
    private var bookmarks: [String: Data] = [:]
    private var started: [URL] = []

    init(_ urls: [URL]) {
        for url in urls {
            guard let data = try? ScopedAccess.bookmark(for: url) else { continue }
            bookmarks[Self.key(url)] = data
            if let resolved = try? ScopedAccess.resolve(data), resolved.didStart {
                started.append(resolved.url)
            }
        }
    }

    func bookmark(for url: URL) -> Data? { bookmarks[Self.key(url)] }

    /// Stops the scopes started for the drop (windows hold their own from here on).
    func end() {
        for url in started { url.stopAccessingSecurityScopedResource() }
        started = []
    }

    private static func key(_ url: URL) -> String { url.standardizedFileURL.path }
}

/// Brings the app forward. Tests replace it, so a test run never takes focus from the
/// developer's other apps.
@MainActor
enum AppActivation {
    static var activate: () -> Void = { NSApp.activate() }
}

/// The window a view is in, once it is in one.
@MainActor
final class WindowReference {
    weak var window: NSWindow?

    /// Brings the window forward, as the selected tab when it is in a tab group.
    func bringForward() {
        guard let window else { return }
        if let group = window.tabGroup, group.selectedWindow !== window {
            group.selectedWindow = window
        }
        window.makeKeyAndOrderFront(nil)
        AppActivation.activate()
    }

    /// Makes the window taller by `points`, its top edge staying where it is as far as the
    /// screen allows (`WindowGrowth`). Not in full screen.
    func growHeight(by points: CGFloat) {
        guard let window, points > 0, !window.styleMask.contains(.fullScreen),
            let screen = window.screen
        else { return }
        let frame = WindowGrowth.frame(
            growing: window.frame, by: points, within: screen.visibleFrame)
        guard frame != window.frame else { return }
        window.setFrame(frame, display: true, animate: true)
    }
}

/// An invisible view that records the window it is placed in.
struct WindowReader: NSViewRepresentable {
    let reference: WindowReference

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.reference = reference
        return view
    }

    func updateNSView(_ view: ReaderView, context: Context) {
        view.reference = reference
    }

    final class ReaderView: NSView {
        var reference: WindowReference?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { reference?.window = window }
        }
    }
}

/// The in-window explanation after a declined (or never-shown) sandbox folder grant. Full
/// Disk Access and Finder permissions do not apply to a sandboxed app — users tried both
/// before giving up (r/macapps report, 2026-07). (doc-01 §5.1 status conventions)
struct FolderAccessBanner: View {
    let folderName: String
    let grant: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: "folder.badge.questionmark")
                .font(.title3)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("ModernPAR needs one-time access to “\(folderName)”")
                    .font(.callout.weight(.semibold))
                Text(
                    "macOS keeps ModernPAR sandboxed, so it can only read and write folders you grant it — Full Disk Access does not apply. Granting a parent folder covers everything inside it, and the grant is remembered."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("Grant Folder Access…", action: grant)
                .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.5))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Folder access needed")
    }
}

/// The in-window explanation for a set carrying the empty-file checksum defect: what is
/// wrong, that the data is probably fine, and the only way out, making the set again, with a
/// button that opens a New PAR2 Set window. The set itself is never repaired.
/// (`Par2EmptyFileDefect`; ROADMAP Phase 9 follow-up)
struct UnreliableChecksumsBanner: View {
    static let makeNewSetTitle = "Make a New Set…"

    let defect: Par2EmptyFileDefect
    let makeNewSet: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.title3)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("This recovery set records wrong checksums")
                    .font(.callout.weight(.semibold))
                Text(defect.explanation)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button(Self.makeNewSetTitle, action: makeNewSet)
                .help("Open a New PAR2 Set window to protect these files again")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.5))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Wrong checksums")
    }
}

/// Lets File ▸ Grant Folder Access… reach the key window's banner action.
public struct GrantFolderAccessAction {
    public let grant: () -> Void
    public init(grant: @escaping () -> Void) { self.grant = grant }
}

extension FocusedValues {
    @Entry public var grantFolderAccessAction: GrantFolderAccessAction?
}

/// The other sets a folder-open found, held while the window asks before opening them.
private struct PendingSets: Equatable {
    let folder: URL
    let anchors: [URL]
}
