import AppKit
import ModernPARCore
import SwiftUI

/// Tabbed Settings mirroring the original's six Preferences panes — Basic / PAR1 / PAR2 /
/// Extraction (the original's Unrar) / Post-Processing / Other — every control bound to a
/// persisted value under the original's defaults key (doc-01 §5). Validation messages
/// reproduce the originals.
///
/// Labels of pickers and fields end in a colon; switches and section headings do not. On/off
/// rows are switches throughout, and a radio group keeps its label above its choices.
///
/// A grouped `Form` scrolls and gives the Settings window no height to size to, so each tab
/// has an explicit frame (`height(of:)`): the window follows it from tab to tab, and a tab is
/// never cut short or left half empty. (ROADMAP Phase 7)
public struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var selection: Tab
    /// Set only by tests: draws that one tab's content without its frame, to measure it.
    private let measuring: Tab?

    public init() {
        _selection = State(initialValue: .basic)
        measuring = nil
    }

    /// Opens on `tab`, as the window would after the user chose it.
    init(showing tab: Tab) {
        _selection = State(initialValue: tab)
        measuring = nil
    }

    init(measuring tab: Tab) {
        _selection = State(initialValue: tab)
        measuring = tab
    }

    enum Tab: CaseIterable, Hashable {
        case basic, par1, par2, extraction, postProcessing, other
    }

    public var body: some View {
        if let measuring {
            content(of: measuring)
        } else {
            TabView(selection: $selection) {
                ForEach(Tab.allCases, id: \.self) { tab in
                    content(of: tab)
                        .frame(width: Self.tabWidth, height: shownHeight(of: tab))
                        .tabItem { label(of: tab) }
                        .tag(tab)
                }
            }
        }
    }

    /// Every tab is this wide.
    static let tabWidth: CGFloat = 560

    /// Each tab's height: its content measured at `tabWidth` (`SettingsTabHeightTests` keeps
    /// the content within it) and a little over, plus room for the rows a choice adds:
    /// Extraction's Folder row with "Inside this folder:", PAR2's block size field with
    /// Manual, and the line under an out-of-range number on PAR1 and PAR2.
    static func height(of tab: Tab, settings: ModernPARCore.Settings) -> CGFloat {
        switch tab {
        case .basic: return 360
        case .par1: return 276
        case .par2: return settings.par2BlockSizeAutomatic ? 250 : 290
        case .extraction:
            return settings.unrarDestinationChoice == .fixed ? 746 : 706
        case .postProcessing: return 420
        case .other: return 410
        }
    }

    /// The height shown: `height(of:)`, but never taller than the screen leaves room for
    /// below the menu bar and the window's title bar and toolbar; a tab that would be, scrolls.
    private func shownHeight(of tab: Tab) -> CGFloat {
        Self.capped(
            Self.height(of: tab, settings: model.settings),
            screenHeight: NSScreen.main?.visibleFrame.height)
    }

    static func capped(_ height: CGFloat, screenHeight: CGFloat?) -> CGFloat {
        min(height, max(300, (screenHeight ?? 900) - windowChrome))
    }

    /// The Settings window's title bar and tab toolbar, with a little margin.
    static let windowChrome: CGFloat = 110

    @ViewBuilder
    private func content(of tab: Tab) -> some View {
        @Bindable var settings = model.settings
        switch tab {
        case .basic: basicTab(settings: $settings)
        case .par1: par1Tab(settings: $settings)
        case .par2: par2Tab(settings: $settings)
        case .extraction: unrarTab(settings: $settings)
        case .postProcessing: postProcessingTab(settings: $settings)
        case .other: otherTab(settings: $settings)
        }
    }

    private func label(of tab: Tab) -> Label<Text, Image> {
        switch tab {
        case .basic: return Label("Basic", systemImage: "gearshape")
        case .par1: return Label("PAR1", systemImage: "1.circle")
        case .par2: return Label("PAR2", systemImage: "shield")
        case .extraction: return Label("Extraction", systemImage: "archivebox")
        case .postProcessing:
            return Label("Post-Processing", systemImage: "arrow.right.doc.on.clipboard")
        case .other: return Label("Other", systemImage: "ellipsis.circle")
        }
    }

    // MARK: - Basic (doc-01 §5.1)

    private func basicTab(settings: Bindable<ModernPARCore.Settings>) -> some View {
        Form {
            Picker("New windows:", selection: settings.defaultMode) {
                Text("Verify and repair").tag(SessionRoute.Mode.verifyRepair)
                Text("Create a set").tag(SessionRoute.Mode.createSet)
            }
            Toggle("Repair automatically after verifying", isOn: settings.autoRepair)
            Toggle(
                "Move PAR files to the Trash after a successful repair or extraction",
                isOn: settings.autoDeleteParFiles)
            Text(
                "After a damaged set is repaired, or once a set whose files are all correct (or were repaired) has its whole archive extracted from the set's window. A partial extraction keeps them, and so does a set that only verifies clean. Nothing is deleted permanently: where there is no Trash, the files stay in place."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            Toggle(
                "Close the window after automatic post-processing",
                isOn: settings.autoCloseAfterPostProcess)
            Toggle("Run unattended", isOn: settings.unattendedOperation)
            Text(
                "Unattended operation never shows per-run dialogs: passwords are declined, name conflicts keep both items, and errors arrive as notifications. The one-time folder-access panel is still shown — nothing can run without it."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }

    // MARK: - Par1 (doc-01 §5.2 — the defaults a new PAR1 create window starts from)

    private func par1Tab(settings: Bindable<ModernPARCore.Settings>) -> some View {
        Form {
            Section("Recovery Files") {
                Picker("Method:", selection: settings.par1VolumeMode) {
                    Text("Based on the number of files")
                        .tag(ModernPARCore.Settings.Par1VolumeMode.byFileCount)
                    Text("Fixed number, independent of the number of files")
                        .tag(ModernPARCore.Settings.Par1VolumeMode.fixed)
                }
                .pickerStyle(.radioGroup)

                if model.settings.par1VolumeMode == .byFileCount {
                    TextField(
                        "Files per recovery file:", value: settings.par1FilesPerVolume,
                        format: .number)
                    if !(1...99).contains(model.settings.par1FilesPerVolume) {
                        validationText("The number of files must be a number between 1 and 99")
                    }
                } else {
                    TextField(
                        "Number of recovery files:", value: settings.par1FixedVolumeCount,
                        format: .number)
                    if !(0...99).contains(model.settings.par1FixedVolumeCount) {
                        validationText(
                            "The number of recovery files must be a number between 0 and 99")
                    }
                }
            }
            Text(
                "A new PAR1 set (File ▸ New PAR1 Set) starts with these values; you can change them for that set in its window."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }

    // MARK: - Par2 (doc-01 §5.3 — the defaults a new create window starts from)

    private func par2Tab(settings: Bindable<ModernPARCore.Settings>) -> some View {
        Form {
            Section {
                TextField(
                    "Level of redundancy (%):", value: settings.par2Redundancy,
                    format: .number)
                if !CreateOptions.redundancyRange.contains(model.settings.par2Redundancy) {
                    validationText("The redundancy percentage must be a number between 1 and 100")
                }
            }
            Section {
                Picker("Block size:", selection: settings.par2BlockSizeAutomatic) {
                    Text("Automatic").tag(true)
                    Text("Manual (KB)").tag(false)
                }
                .pickerStyle(.radioGroup)
                if !model.settings.par2BlockSizeAutomatic {
                    TextField(
                        "Block size (KB):", value: settings.par2BlockSizeKB,
                        format: .number)
                    if !CreateOptions.blockSizeKilobytesRange.contains(
                        model.settings.par2BlockSizeKB)
                    {
                        validationText("The block size must be a number between 1 and 419430")
                    }
                }
                Text(
                    "When uploading to Usenet, set the block size to the size of the data attached to each article. Automatic derives it from the combined size of the files."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Toggle(
                "Limit PAR2 file size to match largest data file",
                isOn: settings.par2LimitFileSize)
        }
        .formStyle(.grouped)
    }

    // MARK: - Unrar (doc-01 §5.4)

    private func unrarTab(settings: Bindable<ModernPARCore.Settings>) -> some View {
        UnrarTab(settings: model.settings)
    }

    // MARK: - Post-processing (doc-01 §5.5)

    private func postProcessingTab(settings: Bindable<ModernPARCore.Settings>) -> some View {
        VStack(spacing: 0) {
            // A grouped form of its own, so the switch is drawn like every other switch row
            // in Settings; as tall as its two rows, the rule list taking the rest.
            Form {
                Toggle(
                    "Automatically post-process files after repair",
                    isOn: settings.autoPostProcess)
                Text(
                    "After a set verifies or repairs successfully, the first rule (top to bottom) whose pattern matches a file in the set fires — one rule per set. When off, use Operation ▸ Run Post-Processing."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
            RuleEditorView()
                .padding([.horizontal, .bottom], 20)
        }
    }

    // MARK: - Other (doc-01 §5.6)

    private func otherTab(settings: Bindable<ModernPARCore.Settings>) -> some View {
        Form {
            Picker(
                "When opening multiple files at the same time:",
                selection: settings.simultaneousProcessing
            ) {
                Text("Process them one by one").tag(false)
                Text("Process them simultaneously").tag(true)
            }
            .pickerStyle(.radioGroup)
            Text(
                "Simultaneous processing runs every window's operation at once, which can thrash slower disks."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            Toggle(
                "When opening a folder, also open the sets in its subfolders",
                isOn: settings.scanSubfoldersForSets)
            Text(
                "Opening a folder opens every PAR set in it, each in its own window. ModernPAR asks first when there are more than \(FolderSetScanner.windowsWithoutAsking)."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            cpuCoreLimitRow(settings: settings)
        }
        .formStyle(.grouped)
    }

    /// The original's "Limit CPU cores used for par2 … of the %d CPU cores" (doc-01 §5.6):
    /// off = every core. PAR2 only — the native PAR1 engines run on one core anyway. A
    /// switch like every other on/off row, with the number on a row of its own beneath it.
    @ViewBuilder
    private func cpuCoreLimitRow(settings: Bindable<ModernPARCore.Settings>) -> some View {
        let cores = model.settings.machineCoreCount
        let limits = model.settings.limitsCPUCores
        Toggle("Limit the CPU cores PAR2 uses", isOn: settings.limitsCPUCores)
        LabeledContent("CPU cores:") {
            HStack(spacing: 6) {
                Text("\(model.settings.cpuCoreLimit) of \(cores)")
                    .monospacedDigit()
                    .accessibilityHidden(true)
                Stepper(
                    "CPU cores for PAR2 processing", value: settings.cpuCoreLimit, in: 1...cores
                )
                .labelsHidden()
                .accessibilityValue("\(model.settings.cpuCoreLimit) of \(cores)")
            }
        }
        .disabled(!limits)
        Text(
            "Off uses every core. The limit caps the cores a PAR2 repair or create uses to compute recovery data, which keeps the Mac responsive during a long run; reading and checking files runs alongside, so a run can use a little more. A verify reads two files at a time, or one at a limit of 1, which can help on a slow or network disk. A change applies to the next run that starts."
        )
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func validationText(_ message: String) -> some View {
        Text(message)
            .font(.caption)
            .foregroundStyle(.red)
    }
}

/// The Extraction pane (the original's Unrar pane; it governs zip and 7z too): keep-broken,
/// destination, conflicts, segments, filename encoding, and the
/// mandatory UnRAR attribution. Split out because the destination picker and the
/// permanent-delete warning carry their own state. (doc-01 §5.4)
private struct UnrarTab: View {
    @Bindable var settings: ModernPARCore.Settings
    @State private var confirmingPermanentDelete = false

    var body: some View {
        Form {
            Toggle("Keep incorrectly expanded (broken) files", isOn: $settings.keepBrokenFiles)

            Section("Destination") {
                Picker("Extract files:", selection: $settings.unrarDestinationChoice) {
                    Text("Inside the folder where the archive is")
                        .tag(UnrarDestinationChoice.besideArchive)
                    Text("Always let me choose a location").tag(UnrarDestinationChoice.ask)
                    Text("Inside this folder:").tag(UnrarDestinationChoice.fixed)
                }
                .pickerStyle(.radioGroup)
                if settings.unrarDestinationChoice == .fixed {
                    LabeledContent("Folder:") {
                        HStack {
                            Text(
                                settings.unrarDestinationDisplayName.isEmpty
                                    ? "None selected" : settings.unrarDestinationDisplayName
                            )
                            .foregroundStyle(
                                settings.unrarDestinationDisplayName.isEmpty
                                    ? .secondary : .primary)
                            Button("Choose…") { chooseFixedFolder() }
                        }
                    }
                }
            }

            Picker("If the destination already exists:", selection: $settings.conflictDefault) {
                Text("Ask what to do").tag(ConflictPolicy.ask)
                Text("Overwrite the existing item").tag(ConflictPolicy.overwrite)
                Text("Keep both (rename the new one)").tag(ConflictPolicy.keepBoth)
                Text("Cancel the extraction").tag(ConflictPolicy.cancel)
            }

            Section("After a Successful Extraction") {
                // Permanent deletion bypasses the Trash, so the setting must NEVER hold (or
                // persist) .deletePermanently until the warning is confirmed — a quit while
                // the alert is up, or an extraction starting meanwhile, would otherwise act
                // on an unconfirmed destructive choice. The proxy binding routes that one
                // selection through the alert instead of the setting. (Phase 7 review)
                Picker("Segments:", selection: segmentDisposalProxy) {
                    Text("Move segments to the Trash").tag(SegmentDisposal.moveToTrash)
                    Text("Leave segments alone").tag(SegmentDisposal.leave)
                    Text("Delete segments permanently").tag(SegmentDisposal.deletePermanently)
                }
                .pickerStyle(.radioGroup)
                Text("Applies to the volumes of a RAR set. Zip and 7z archives are left in place.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Picker(
                "File name encoding (legacy RAR archives):",
                selection: $settings.filenameEncodingIANAName
            ) {
                Text("Automatic (UTF-8, ask when unclear)").tag("")
                ForEach(Self.encodingChoices, id: \.iana) { choice in
                    Text(choice.label).tag(choice.iana)
                }
            }

            Section {
                // The UnRAR license's attribution obligation: ship this paragraph verbatim
                // in the app's documentation/acknowledgements. (ARCHITECTURE.md §1.4)
                Text(SettingsView.unrarAcknowledgement)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .formStyle(.grouped)
        .alert("Delete segments permanently?", isPresented: $confirmingPermanentDelete) {
            Button("Delete Permanently", role: .destructive) {
                settings.segmentDisposal = .deletePermanently
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "After a successful extraction the archive segments will be deleted immediately, bypassing the Trash. This cannot be undone."
            )
        }
    }

    /// Reads the live setting; arming `.deletePermanently` is deferred to the alert's
    /// confirm button, so the radio shows the pending choice only while the alert is up.
    private var segmentDisposalProxy: Binding<SegmentDisposal> {
        Binding(
            get: {
                confirmingPermanentDelete ? .deletePermanently : settings.segmentDisposal
            },
            set: { choice in
                if choice == .deletePermanently {
                    confirmingPermanentDelete = true
                } else {
                    settings.segmentDisposal = choice
                }
            })
    }

    private func chooseFixedFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose the folder where extracted items will always be placed."
        panel.prompt = "Use This Folder"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let bookmark = try? ScopedAccess.bookmark(for: url) else {
            // A silent dead end would leave the user staring at "None selected" — name the
            // failure (exotic network/ejectable volumes can refuse bookmarks).
            let alert = NSAlert()
            alert.messageText = "This folder cannot be used"
            alert.informativeText =
                "ModernPAR could not create a persistent grant for “\(url.lastPathComponent)”. Choose a folder on a local volume."
            alert.runModal()
            return
        }
        settings.unrarDestinationBookmark = bookmark
        settings.unrarDestinationDisplayName = url.lastPathComponent
    }

    /// Curated legacy-RAR name encodings (IANA names), mirroring the original's
    /// EncodingSelection table. (doc-01 §3.7)
    static let encodingChoices: [(iana: String, label: String)] = [
        ("windows-1252", "Western (Windows Latin 1)"),
        ("windows-1250", "Central European (Windows)"),
        ("windows-1251", "Cyrillic (Windows)"),
        ("ibm866", "Cyrillic (DOS)"),
        ("ibm437", "Latin-US (DOS)"),
        ("shift_jis", "Japanese (Shift JIS)"),
        ("euc-kr", "Korean (EUC)"),
        ("gb18030", "Chinese Simplified (GB18030)"),
        ("big5", "Chinese Traditional (Big5)"),
        ("windows-1253", "Greek (Windows)"),
        ("windows-1254", "Turkish (Windows)"),
        ("windows-1255", "Hebrew (Windows)"),
        ("windows-1256", "Arabic (Windows)"),
    ]
}

extension SettingsView {
    /// RAR extraction is powered by RARLAB's UnRAR source (unrarsrc 7.2.4). The second
    /// paragraph is the license's mandatory attribution text, reproduced VERBATIM starting
    /// from "UnRAR source code" — do not edit it. (docs/research/05; ARCHITECTURE.md §1.4)
    static let unrarAcknowledgement = """
        RAR extraction is powered by the UnRAR utility, copyright © Alexander L. Roshal. \
        ModernPAR uses UnRAR for extraction only.

        UnRAR source code may be used in any software to handle \
        RAR archives without limitations free of charge, but cannot be \
        used to develop RAR (WinRAR) compatible archiver and to \
        re-create RAR compression algorithm, which is proprietary. \
        Distribution of modified UnRAR source code in separate form \
        or as a part of other software is permitted, provided that \
        full text of this paragraph, starting from "UnRAR source code" \
        words, is included in license, or in documentation if license \
        is not available, and in source code comments of resulting package.
        """
}
