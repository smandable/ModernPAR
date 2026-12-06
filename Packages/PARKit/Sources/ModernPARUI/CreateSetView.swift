import AppKit
import ModernPARCore
import SwiftUI
import UniformTypeIdentifiers

/// The build-a-set window (ROADMAP Phase 6): add source files and folders (PAR2: anything under
/// one common folder, subfolders included; PAR1: one folder), pick
/// redundancy / block size / scheme, and Create → a `.par2` index + recovery volumes land in
/// the source folder. Runs through the same `OperationSession` + `EngineEvent` machinery as
/// verify/extract, so progress, the output pane, and cancellation are identical.
struct CreateSetView: View {
    @Environment(AppModel.self) private var model
    @Bindable var session: OperationSession
    @State private var create: CreateModel
    @State private var selection: Set<URL> = []
    @State private var outputName: String = ""
    @State private var showOutput = true
    /// A new create window starts from the matching Settings tab's persisted defaults —
    /// applied once, then the window's own knobs take over. (doc-01 §5.2/§5.3)
    @State private var seededFromSettings = false
    /// The "PAR set created" notification.
    @State private var completionNotifier = CompletionNotifier()
    /// The summary's height as drawn, part of what must stay in view above the Log.
    @State private var summaryHeight: CGFloat = 0

    /// The file list's smallest height: a header row and about two rows.
    private static let fileListMinimum: CGFloat = 84

    /// The window's route id — the key for files a Finder service staged for this window
    /// (`CreateSourcesInbox`).
    private let routeID: UUID?

    init(session: OperationSession, kind: ParKind = .par2, routeID: UUID? = nil) {
        self.session = session
        self.routeID = routeID
        _create = State(initialValue: CreateModel(kind: kind))
    }

    private var isPar1: Bool { create.kind == .par1 }

    /// The original's DocStatus10: files are staged but nothing has been written yet.
    private var displayStatus: DocStatus {
        if session.docStatus == .waitingToStart, !create.items.isEmpty {
            return .newParFileNeeded
        }
        return session.docStatus
    }

    var body: some View {
        @Bindable var create = create
        // At the default window size (700×480) there is room for every option and the
        // summary only if nothing else is greedy: the options get their height first (the
        // file list keeps a small minimum and takes whatever is left), the summary sits below
        // the options outside their scroll view so it is always in view, and the output pane
        // stays out of the way until a run has written something to it.
        VStack(spacing: 0) {
            // The Log opens at its own height under a divider the user can drag. The list,
            // the whole form and the summary keep their room: when they and the Log do not
            // both fit, showing the Log makes the window taller.
            LogSplit(
                showsLog: showOutput && !session.log.isEmpty, lines: session.log,
                contentMinimum: Self.fileListMinimum + 1 + optionsHeight + summaryHeight,
                growsWindow: true, heightKey: "CreateLogPaneHeight"
            ) {
                VStack(spacing: 0) {
                    fileList
                        .frame(minHeight: Self.fileListMinimum, idealHeight: 160)
                    Divider()
                    optionsForm
                        .frame(minHeight: min(120, optionsHeight), idealHeight: optionsHeight)
                        .frame(maxHeight: optionsHeight)
                        .layoutPriority(1)
                    VStack(spacing: 0) { summary }
                        .onGeometryChange(for: CGFloat.self) {
                            $0.size.height
                        } action: {
                            summaryHeight = $0
                        }
                }
            }
            Divider()
            // An empty create window has nothing to report yet.
            StatusBar(
                docStatus: displayStatus, progress: session.progress,
                isBusy: session.isBusy,
                idleText: IdleStatusText.make(
                    docStatus: displayStatus, isBusy: session.isBusy, isWaitingForTurn: false,
                    hasDocument: false, isArchive: false),
                onCancel: { session.cancel() })
        }
        .frame(minWidth: 560, minHeight: 460)
        .navigationTitle(isPar1 ? MenuTitles.newPar1Set : MenuTitles.newPar2Set)
        .onAppear {
            guard !seededFromSettings else { return }
            seededFromSettings = true
            if isPar1 {
                create.par1VolumeMode = model.settings.par1VolumeMode
                create.par1FilesPerVolume = model.settings.par1FilesPerVolume
                create.par1FixedVolumeCount = model.settings.par1FixedVolumeCount
            } else {
                create.options = model.settings.par2CreateOptions
            }
        }
        .focusedSceneValue(\.activeSession, session)
        .focusedSceneValue(\.createSetAction, createAction)
        .focusedSceneValue(\.addFilesAction, addFilesAction)
        .focusedSceneValue(
            \.logPaneToggle, LogPaneToggle(isShown: showOutput, toggle: { showOutput.toggle() })
        )
        .modifier(CreateSourcesInbox(routeID: routeID, create: create, session: session))
        .dropDestination(for: URL.self) { urls, _ in
            guard !session.isBusy else { return false }
            Task { await create.addInBackground(urls) }
            return true
        }
        .onChange(of: session.runEnded) { _, _ in
            // "PAR set created" / "Could not create the PAR set".
            completionNotifier.runEnded(session, settings: model.settings)
        }
        .onChange(of: session.docStatus) { _, status in
            // Reveal the created set in Finder on success (the original's behavior).
            guard status == .createdSuccessfully, let placed = session.placedURL else { return }
            NSWorkspace.shared.activateFileViewerSelecting([placed])
        }
        .toolbar(id: "create-window") { createToolbar }
    }

    /// The window's toolbar. It has an id, so it can be customized and shown as icons and
    /// text; Create, the window's main action, shows its title either way.
    @ToolbarContentBuilder private var createToolbar: some CustomizableToolbarContent {
        ToolbarItem(id: "add-files", placement: .primaryAction) {
            Button {
                addFilesAction.perform()
            } label: {
                Label("Add Files", systemImage: "plus")
            }
            .help(
                isPar1
                    ? "Add source files to protect (all must be in one folder)"
                    : "Add files or folders to protect (a folder adds everything inside it)"
            )
            .disabled(!addFilesAction.isEnabled)
        }

        ToolbarItem(id: "log", placement: .primaryAction) {
            Button {
                showOutput.toggle()
            } label: {
                Label(ParOutputPane.name, systemImage: "text.alignleft")
            }
            .help(LogPaneTitles.toggle(isShown: showOutput))
        }

        if session.placedURL != nil && session.docStatus == .createdSuccessfully {
            ToolbarItem(id: "show-in-finder", placement: .primaryAction) {
                Button {
                    if let placed = session.placedURL {
                        NSWorkspace.shared.activateFileViewerSelecting([placed])
                    }
                } label: {
                    Label("Show in Finder", systemImage: "magnifyingglass")
                }
                .help("Reveal the created recovery set in Finder")
            }
        }

        // Operation ▸ Create Set (⌘↩) does the same; ⇧⌘S stays File ▸ New PAR2 Set.
        ToolbarItem(id: "create", placement: .primaryAction) {
            Button {
                createAction.perform()
            } label: {
                Label("Create", systemImage: "shield.lefthalf.filled")
            }
            .labelStyle(.titleAndIcon)
            .disabled(!createAction.isEnabled)
            .help(
                isPar1
                    ? "Create the PAR1 recovery set (⌘↩)" : "Create the PAR2 recovery set (⌘↩)")
        }
    }

    // MARK: - File list

    private var fileList: some View {
        Table(create.items, selection: $selection) {
            // Usenet names differ at their ends (part01, part02), so the middle is what gives.
            TableColumn("Name") { item in
                Text(item.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.name)
            }
            TableColumn("Size") { item in
                Text(
                    create.leavesOut(item)
                        ? "Empty — left out" : item.sizeBytes.formatted(.byteCount(style: .file))
                )
                .monospacedDigit().foregroundStyle(.secondary)
            }
            .width(min: 80, ideal: 100)
        }
        .accessibilityLabel("Files to protect")
        .contextMenu(forSelectionType: URL.self) { _ in
            Button("Remove", role: .destructive) { removeSelected() }
        }
        .onDeleteCommand { removeSelected() }
        .overlay {
            if create.isCollecting {
                ProgressView("Looking through the folders…")
                    .padding(12)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            } else if create.items.isEmpty {
                ContentUnavailableView(
                    "No files yet",
                    systemImage: "doc.badge.plus",
                    description: Text(
                        isPar1
                            ? "Add or drop the files to protect. They must all be in one folder."
                            : "Add or drop the files or folders to protect. Folders are added with everything inside them."
                    ))
            }
        }
    }

    // MARK: - Options

    private var optionsForm: some View {
        @Bindable var create = create
        return Form {
            Section {
                LabeledContent("Output name") {
                    TextField("Output name", text: $outputName, prompt: Text(create.defaultParName))
                        .labelsHidden()
                        .accessibilityLabel("Output name")
                        .frame(maxWidth: 220)
                        .disabled(session.isBusy)
                }
                if isPar1 {
                    par1Options(create: $create)
                } else {
                    par2Options(create: $create)
                }
            }
        }
        .formStyle(.grouped)
    }

    /// The height the options need without scrolling: one grouped-form row per control, plus
    /// the section's insets. A little generous, so the form never scrolls when it has room;
    /// any slack goes to the file list once the window is taller than this.
    private var optionsHeight: CGFloat {
        let rowHeight: CGFloat = 38
        let insets: CGFloat = 34
        var rows: CGFloat = 1  // output name
        if isPar1 {
            rows += 2  // recovery file mode + its number
        } else {
            rows += 4  // redundancy, block size, file sizes, number of files
            if create.options.recoveryFileCount != nil { rows += 0.4 }  // the sizes subtitle
        }
        return rows * rowHeight + insets
    }

    // MARK: - Summary

    /// What the set will be — the file count, blocks and, for PAR2, the recovery files — and
    /// anything wrong with it. Lives outside the options' scroll view so it stays in view.
    @ViewBuilder
    private var summary: some View {
        let messages =
            (create.emptyFilesNote.map { [($0, Color.secondary)] } ?? [])
            + (create.lastRejection.map { [($0, Color.orange)] } ?? [])
            + create.shownValidationErrors.map { ($0, Color.red) }
        if !create.items.isEmpty || !messages.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if !create.items.isEmpty {
                    Group {
                        Grid(
                            alignment: .leadingFirstTextBaseline, horizontalSpacing: 12,
                            verticalSpacing: 4
                        ) {
                            ForEach(summaryRows, id: \.label) { row in
                                GridRow {
                                    Text(row.label).foregroundStyle(.secondary)
                                        .gridColumnAlignment(.trailing)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(row.value)
                                        if let detail = row.detail {
                                            Text(detail).font(.callout).foregroundStyle(.secondary)
                                        }
                                    }
                                    .monospacedDigit()
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                    }
                    .background(.quinary, in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Set preview")
                }
                ForEach(messages, id: \.0) { message, color in
                    Text(message).font(.callout).foregroundStyle(color)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(SpokenMessage.text(message, color: color))
                }
            }
            // The grouped form above caps its sections at this width; match it.
            .frame(maxWidth: 704, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 20)
            .padding(.bottom, 12)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private struct SummaryRow {
        let label: String
        let value: String
        var detail: String?
    }

    private var summaryRows: [SummaryRow] {
        let bytes = { (value: UInt64) in value.formatted(.byteCount(style: .file)) }
        let set = "\(CountText.make(create.includedItemCount, "file")), \(bytes(create.totalBytes))"
        let folderRow = create.root.map {
            SummaryRow(
                label: "Folder", value: ($0.path as NSString).abbreviatingWithTildeInPath,
                detail: isPar1
                    ? nil
                    : "The recovery files are written here; files in its subfolders are stored with their paths."
            )
        }
        if isPar1 {
            let volumes = create.par1VolumeCount
            let volumeSize = bytes(create.items.map(\.sizeBytes).max() ?? 0)
            return (folderRow.map { [$0] } ?? []) + [
                SummaryRow(label: "Set", value: set),
                SummaryRow(
                    label: "Recovery files",
                    value: "\(CountText.make(volumes, "recovery file")), each \(volumeSize)"),
            ]
        }
        var rows =
            (folderRow.map { [$0] } ?? []) + [
                SummaryRow(
                    label: "Set",
                    value:
                        "\(set) · \(create.sourceBlockCount.formatted()) source + \(create.recoveryBlockCount.formatted()) recovery blocks of \(bytes(create.effectiveBlockSize))"
                )
            ]
        if let preview = create.recoveryPreview {
            rows.append(
                SummaryRow(
                    label: "Recovery files", value: preview.summary,
                    detail: preview.detail.isEmpty ? nil : preview.detail))
        }
        return rows
    }

    @ViewBuilder
    private func par2Options(create: Bindable<CreateModel>) -> some View {
        // The value sits at the right beside its stepper, as every other row's does.
        LabeledContent("Redundancy") {
            HStack(spacing: 6) {
                Text("\(self.create.options.redundancyPercent)%")
                    .monospacedDigit()
                    .accessibilityHidden(true)
                Stepper(
                    "Redundancy", value: create.options.redundancyPercent,
                    in: CreateOptions.redundancyRange
                )
                .labelsHidden()
                .accessibilityValue("\(self.create.options.redundancyPercent)%")
            }
            .disabled(session.isBusy)
        }

        // Each choice keeps its value field in its own row, so a manual block size or a
        // chosen file count doesn't add rows: every option fits the default window.
        LabeledContent("Block size") {
            HStack(spacing: 6) {
                Picker("Block size", selection: blockSizeMode) {
                    Text("Automatic").tag(BlockSizeMode.automatic)
                    Text("Manual (KB)").tag(BlockSizeMode.manual)
                }
                .labelsHidden()
                .fixedSize()
                if case .manual = blockSizeMode.wrappedValue {
                    TextField("KB", value: manualKilobytes, format: .number)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 80)
                }
            }
            .disabled(session.isBusy)
        }

        // par2 refuses -n with -l: a chosen number of files always shares the blocks out
        // evenly. The size picker then shows "Uniform size", locked, and says why; the user's
        // own choice is kept and comes back with "Automatic".
        Picker(selection: fileScheme) {
            Text("Limit to largest data file").tag(CreateOptions.FileScheme.limitToLargest)
            Text("Uniform size").tag(CreateOptions.FileScheme.uniform)
        } label: {
            Text("Recovery file sizes")
            if self.create.options.recoveryFileCount != nil {
                Text("Always uniform when you choose the number of files")
            }
        }
        .accessibilityLabel("Recovery file sizes")
        .disabled(session.isBusy || self.create.options.recoveryFileCount != nil)

        LabeledContent("Number of recovery files") {
            HStack(spacing: 6) {
                Picker("Number of recovery files", selection: fileCountMode) {
                    Text("Automatic").tag(FileCountMode.automatic)
                    Text("Choose a number").tag(FileCountMode.chosen)
                }
                .labelsHidden()
                .fixedSize()
                if self.create.options.recoveryFileCount != nil {
                    TextField("Recovery files", value: chosenFileCount, format: .number)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 60)
                    Stepper(
                        "Recovery files", value: chosenFileCount,
                        in: CreateOptions
                            .minimumRecoveryFileCount...self.create
                            .maximumRecoveryFileCount
                    )
                    .labelsHidden()
                }
            }
            .disabled(session.isBusy)
        }
    }

    /// The original's SaveOptions panel: the number of recovery files (.p01, .p02…) from the
    /// file count, or fixed. (doc-01 §5.2/§6; ROADMAP Phase 8)
    @ViewBuilder
    private func par1Options(create: Bindable<CreateModel>) -> some View {
        Picker("Number of recovery files", selection: create.par1VolumeMode) {
            Text("Based on the number of files")
                .tag(ModernPARCore.Settings.Par1VolumeMode.byFileCount)
            Text("Fixed number").tag(ModernPARCore.Settings.Par1VolumeMode.fixed)
        }
        .disabled(session.isBusy)
        // The label sits in the row, not squeezed into the field's 120 points (where it
        // wrapped onto three lines and was cut off).
        if self.create.par1VolumeMode == .byFileCount {
            LabeledContent("Files per recovery file") {
                TextField(
                    "Files per recovery file", value: create.par1FilesPerVolume, format: .number
                )
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .frame(width: 80)
                .disabled(session.isBusy)
            }
        } else {
            LabeledContent("Recovery files") {
                TextField("Recovery files", value: create.par1FixedVolumeCount, format: .number)
                    .labelsHidden()
                    .multilineTextAlignment(.trailing)
                    .frame(width: 80)
                    .disabled(session.isBusy)
            }
        }
    }

    // MARK: - Recovery-file binding glue

    private enum FileCountMode: Hashable { case automatic, chosen }

    /// Shows the scheme the engine will use: uniform while a count is chosen.
    private var fileScheme: Binding<CreateOptions.FileScheme> {
        Binding(
            get: { create.options.effectiveFileScheme },
            set: { create.options.fileScheme = $0 })
    }

    private var fileCountMode: Binding<FileCountMode> {
        Binding(
            get: { create.options.recoveryFileCount == nil ? .automatic : .chosen },
            set: { mode in
                switch mode {
                case .automatic:
                    create.options.recoveryFileCount = nil
                case .chosen:
                    guard create.options.recoveryFileCount == nil else { return }
                    // Start from what Automatic would have made, so the preview doesn't jump.
                    create.options.recoveryFileCount = max(1, create.automaticRecoveryFileCount)
                }
            })
    }

    private var chosenFileCount: Binding<Int> {
        Binding(
            get: { create.options.recoveryFileCount ?? 1 },
            set: {
                create.options.recoveryFileCount = max(CreateOptions.minimumRecoveryFileCount, $0)
            })
    }

    // MARK: - Block-size binding glue

    private enum BlockSizeMode: Hashable { case automatic, manual }

    private var blockSizeMode: Binding<BlockSizeMode> {
        Binding(
            get: {
                if case .kilobytes = create.options.blockSize {
                    return .manual
                } else {
                    return .automatic
                }
            },
            set: { mode in
                switch mode {
                case .automatic: create.options.blockSize = .automatic
                case .manual: create.options.blockSize = .kilobytes(currentManualKB())
                }
            })
    }

    private var manualKilobytes: Binding<Int> {
        Binding(
            get: { currentManualKB() },
            set: { create.options.blockSize = .kilobytes(max(1, $0)) })
    }

    private func currentManualKB() -> Int {
        if case .kilobytes(let kb) = create.options.blockSize { return kb }
        // Seed the manual field from the current automatic size, ROUNDED to the nearest KB
        // (truncating would seed a smaller block than the automatic preview just showed).
        return max(1, Int((create.effectiveBlockSize + 512) / 1024))
    }

    // MARK: - Actions

    private func removeSelected() {
        create.remove(selection)
        selection.removeAll()
    }

    /// What the toolbar's Add Files button and Operation ▸ Add Files… run.
    private var addFilesAction: WindowCommandAction {
        let create = create
        return WindowCommandAction(isEnabled: !session.isBusy && !create.isCollecting) {
            if let urls = AddFilesPanel.present(startingIn: create.root, kind: create.kind) {
                Task { await create.addInBackground(urls) }
            }
        }
    }

    /// What the toolbar Create button and Operation ▸ Create Set run.
    private var createAction: CreateSetAction {
        CreateSetAction(isBusy: session.isBusy, canCreate: create.canCreate, run: runCreate)
    }

    private func runCreate() {
        guard create.canCreate, let folder = create.root,
            let creator = model.creator(for: create.kind)
        else { return }

        // Acquire read-write access covering the set's root (every source file is inside it).
        // A remembered grant may be the root itself OR an ancestor — pass that bookmark
        // straight through (re-minting a child bookmark would need the scope open). The
        // OUTPUT, however, must always go in the ROOT, never the granted ancestor, or the
        // recovery files separate from the data they protect and record names prefixed with
        // the wrong folders. (Phase 6 review)
        let folderBookmark: Data?
        if let remembered = FolderAccessStore.bookmark(forFolder: folder) {
            folderBookmark = remembered
        } else if let chosen = FolderGrantPanel.present(suggestedFolder: folder) {
            FolderAccessStore.remember(chosen)
            folderBookmark = try? ScopedAccess.bookmark(for: chosen)
        } else {
            session.note("Create canceled — folder access is needed to write the recovery files.")
            return
        }

        let parFile = folder.appendingPathComponent(sanitizedParName())
        session.startCreate(
            create.makeRequest(parFile: parFile, folderBookmark: folderBookmark), using: creator)
    }

    /// The output file name as a `.par2`/`.par`, defaulting to the set's folder/first-file
    /// name.
    private func sanitizedParName() -> String {
        let ext = isPar1 ? ".par" : ".par2"
        var base = outputName.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty { base = create.defaultParName }
        // Single safe path component, always the kind's extension.
        base = (base as NSString).lastPathComponent
        for suffix in [".par2", ".par"] where base.lowercased().hasSuffix(suffix) {
            base = String(base.dropLast(suffix.count))
        }
        // Reject names that reduce to nothing meaningful (".", "..", "/", all-dots, hidden)
        // so we never produce ".par2" or "..par2" in the user's folder.
        let stripped = base.trimmingCharacters(in: CharacterSet(charactersIn: ". /"))
        if stripped.isEmpty { base = create.defaultParName }
        if base.trimmingCharacters(in: CharacterSet(charactersIn: ". /")).isEmpty {
            base = "recovery"
        }
        return base + ext
    }
}

/// Open panel for adding source files (and folders) to a new set; when a root is already
/// established, it opens there. (ROADMAP Phase 6)
@MainActor
enum AddFilesPanel {
    static func present(startingIn folder: URL?, kind: ParKind = .par2) -> [URL]? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true  // a folder adds all its files
        panel.allowsMultipleSelection = true
        panel.message =
            kind == .par1
            ? "Choose the files to protect (they must all be in one folder)."
            : "Choose the files or folders to protect (all inside one common folder)."
        panel.prompt = "Add"
        if let folder { panel.directoryURL = folder }
        return panel.runModal() == .OK ? panel.urls : nil
    }
}

/// The create window's Create command, for the toolbar button and Operation ▸ Create Set
/// alike: available while the window is idle and its files and options make a valid set.
public struct CreateSetAction {
    public let isEnabled: Bool
    private let run: () -> Void

    init(isBusy: Bool, canCreate: Bool, run: @escaping () -> Void) {
        isEnabled = !isBusy && canCreate
        self.run = run
    }

    /// Starts the create, if it is available.
    public func perform() {
        guard isEnabled else { return }
        run()
    }
}

extension FocusedValues {
    @Entry public var createSetAction: CreateSetAction?
}

/// "1 file", "3 files": a count with its noun in the right number.
enum CountText {
    static func make(_ count: Int, _ singular: String, plural: String? = nil) -> String {
        "\(count.formatted()) \(count == 1 ? singular : plural ?? singular + "s")"
    }
}
