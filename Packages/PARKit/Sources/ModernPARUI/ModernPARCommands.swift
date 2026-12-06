import ModernPARCore
import SwiftUI

/// Menu commands + keyboard shortcuts, mirroring the original's menu map. Pure SwiftUI — no
/// AppKit needed for menus; panels go through the powerbox helpers. (ARCHITECTURE.md §7.3)
public struct ModernPARCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.activeSession) private var activeSession
    @FocusedValue(\.fileTableActions) private var fileTableActions
    @FocusedValue(\.fileRowActions) private var fileRowActions
    @FocusedValue(\.grantFolderAccessAction) private var grantFolderAccessAction
    @FocusedValue(\.createSetAction) private var createSetAction
    @FocusedValue(\.logPaneToggle) private var logPaneToggle
    @FocusedValue(\.extractAction) private var extractAction
    @FocusedValue(\.addFilesAction) private var addFilesAction
    @FocusedValue(\.emptyWindowOpener) private var emptyWindowOpener
    private let model: AppModel

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some Commands {
        // Edit-menu extras (doc-01 §7.1, v3.7). Copying the selected file names rides the
        // standard Edit ▸ Copy through the table's `.copyable` — no custom item needed.
        CommandGroup(after: .pasteboard) {
            Button(MenuTitles.selectFilesWithProblems) {
                fileTableActions?.selectAllNonOK()
            }
            .disabled(fileTableActions == nil || activeSession == nil)
        }

        // The New items together, then the ways to open what exists.
        CommandGroup(after: .newItem) {
            Button(MenuTitles.newPar2Set) {
                openNew(SessionRoute(mode: .createSet))
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])

            // PAR1 authoring rides the native RS engine (ROADMAP Phase 8; the original's
            // onNewPar1:).
            Button(MenuTitles.newPar1Set) {
                openNew(SessionRoute(mode: .createSet, createsPar1: true))
            }

            Divider()

            // Opens a PAR set, a checksum file, an archive or a folder: whatever it is, it is
            // verified, checked or extracted as a Finder open would be.
            Button(MenuTitles.open) {
                if let url = OpenSetPanel.present() { open(url) }
            }
            .keyboardShortcut("o")

            Menu(MenuTitles.openRecent) {
                RecentItemsMenuContent(recents: model.recents, open: openRecent)
            }

            Button(MenuTitles.extractArchive) {
                guard let url = OpenArchivePanel.present() else { return }
                if let emptyWindowOpener {
                    emptyWindowOpener.open(url)
                } else {
                    openWindow(value: model.makeRoute(extracting: url))
                }
            }
            .keyboardShortcut("u")

            Divider()

            // Re-shows the one-time sandbox folder grant after a decline — the same action
            // as the window's banner button, reachable when the banner is scrolled away.
            Button("Grant Folder Access…") {
                grantFolderAccessAction?.grant()
            }
            .disabled(grantFolderAccessAction == nil)

            Divider()

            // The verify list's selection, like Finder's File menu: Show in Finder, and
            // Quick Look on ⌘Y (Space in the list does the same).
            Button(
                MemberFileActions.title(
                    "Show in Finder", selected: fileRowActions?.selectionCount ?? 0)
            ) {
                fileRowActions?.revealSelection?()
            }
            .disabled(fileRowActions?.revealSelection == nil)

            // With the Quick Look panel key, no set window is focused; ⌘Y still closes it.
            Button(
                MemberFileActions.title(
                    "Quick Look", selected: fileRowActions?.selectionCount ?? 0)
            ) {
                if let toggle = fileRowActions?.toggleQuickLook {
                    toggle()
                } else {
                    QuickLookOwner.shared.close()
                }
            }
            .keyboardShortcut("y")
            .disabled(fileRowActions?.toggleQuickLook == nil && !QuickLookOwner.shared.isShowing)
        }

        // The Log pane, as the toolbar's Log button shows and hides it.
        CommandGroup(before: .toolbar) {
            Button(logPaneToggle?.title ?? LogPaneTitles.toggle(isShown: false)) {
                logPaneToggle?.perform()
            }
            .disabled(logPaneToggle == nil)

            Divider()
        }

        CommandMenu("Operation") {
            // Verifies and repairs whatever "Repair automatically" says: the deliberate repair.
            Button(MenuTitles.verifyAndRepair) {
                activeSession?.requestVerify(using: model.par2Engine, autoRepair: true)
            }
            .keyboardShortcut("r")
            // Repairing a set whose checksums are shifted overwrites intact files with
            // shifted copies, so the command is unavailable for one. (`Par2EmptyFileDefect`)
            // A checksum file (SFV, MD5) has nothing to repair with.
            .disabled(
                par2CommandsUnavailable || activeSession?.emptyFileDefect != nil
                    || activeSession?.checksumFormat != nil)

            // Always verify-only — the deliberate no-side-effects check, distinct from the
            // toolbar Verify which follows the auto-repair preference: it neither repairs nor
            // post-processes. Disabled for archive sessions: running the PAR2 engine against
            // a .rar anchor is never meaningful.
            Button(MenuTitles.verifyOnly) {
                activeSession?.requestVerify(
                    using: model.par2Engine, autoRepair: false, verifyOnly: true)
            }
            .keyboardShortcut("k")
            .disabled(par2CommandsUnavailable)

            // An archive window's Extract button: extracts the open archive again.
            Button(MenuTitles.extract) {
                extractAction?.perform()
            }
            .disabled(extractAction?.isEnabled != true)

            Divider()

            // A create window's Add Files button.
            Button(MenuTitles.addFiles) {
                addFilesAction?.perform()
            }
            .keyboardShortcut("a", modifiers: [.command, .shift])
            .disabled(addFilesAction?.isEnabled != true)

            // The create window's Create button. Not ⇧⌘S: that is File ▸ New PAR2 Set.
            Button(MenuTitles.createSet) {
                createSetAction?.perform()
            }
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(createSetAction?.isEnabled != true)

            Divider()

            Button(MenuTitles.cancelOperation) {
                activeSession?.cancel()
            }
            .keyboardShortcut(".", modifiers: .command)
            .disabled(activeSession?.isBusy != true)

            Divider()

            // The original's Process ▸ Apply Rule: run post-processing manually — the path
            // for when "Automatically post-process" is off. (doc-01 §4; ROADMAP Phase 5)
            Button(MenuTitles.runPostProcessing) {
                guard let activeSession else { return }
                PostProcessor.apply(session: activeSession, model: model, manual: true)
            }
            .disabled(par2CommandsUnavailable)
        }

        // In-app help instead of a Help book (ROADMAP Phase 8).
        CommandGroup(replacing: .help) {
            Button("ModernPAR Help") {
                openWindow(id: "modernpar-help")
            }
            .keyboardShortcut("?", modifiers: .command)

            Divider()

            // Bundled licenses + GPL corresponding-source offer (ROADMAP Phase 9).
            Button("Acknowledgements") {
                openWindow(id: "modernpar-acknowledgements")
            }
        }
    }

    /// Opens what the user chose: into the key window when it is still empty and untouched
    /// (`EmptyWindowOpener`), as a Finder open does, otherwise in a window of its own.
    private func open(_ url: URL, bookmark: Data? = nil) {
        if let emptyWindowOpener {
            emptyWindowOpener.open(url, bookmark: bookmark)
        } else {
            openWindow(value: model.makeRoute(opening: url, bookmark: bookmark))
        }
    }

    /// An Open Recent item: opened as any open is, or, when it is gone, said so and taken
    /// off the list.
    private func openRecent(_ item: RecentItem) {
        switch RecentOpening.resolve(item, in: model.recents) {
        case .open(let url, let bookmark):
            open(url, bookmark: bookmark)
        case .gone(let name):
            RecentOpening.reportGone(name: name)
        }
    }

    /// A new create window, which takes the place of an empty, untouched key window.
    private func openNew(_ route: SessionRoute) {
        if let emptyWindowOpener {
            emptyWindowOpener.replace(with: route)
        } else {
            openWindow(value: route)
        }
    }

    /// Verify/Repair require a non-archive anchor and an idle session — running the PAR2
    /// engine against a .rar/.zip anchor (e.g. after a chained extraction moved the anchor to
    /// the payload) is never meaningful and would wipe the extraction results. Reads the
    /// session's cached flag: menu validation must never sniff file bytes. (Phase 8 review)
    private var par2CommandsUnavailable: Bool {
        guard let session = activeSession, session.anchorURL != nil, !session.isBusy
        else { return true }
        return session.anchorIsArchive
    }
}

/// The menu items' titles, in one place so Help and the menus say the same thing.
enum MenuTitles {
    static let newPar2Set = "New PAR2 Set"
    static let newPar1Set = "New PAR1 Set"
    static let open = "Open…"
    static let openRecent = "Open Recent"
    static let extractArchive = "Extract Archive…"
    static let selectFilesWithProblems = "Select Files with Problems"
    static let verifyAndRepair = "Verify and Repair"
    static let verifyOnly = "Verify Only"
    static let extract = "Extract"
    static let addFiles = "Add Files…"
    static let createSet = "Create Set"
    static let cancelOperation = "Cancel Operation"
    static let runPostProcessing = "Run Post-Processing"
}
