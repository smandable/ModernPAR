import AppKit
import ModernPARCore
import SwiftUI
import UniformTypeIdentifiers

/// The post-processing rules editor (the original's Preferences ▸ Post-processing list with
/// New/Modify/Delete/Up/Down/Standard, `EditPPRuleController`), behaving like a Mac list:
/// double-click or Return edits the selected rule, the Delete key deletes it, and rows
/// reorder by dragging. The built-in Unrar rule is pinned last and cannot be edited,
/// deleted, or moved. (doc-01 §4.2; ROADMAP Phase 7)
struct RuleEditorView: View {
    @Environment(AppModel.self) private var model
    @State private var selection: UUID?
    @State private var sheet: RuleSheet?
    @State private var confirmingDefaults = false

    private enum RuleSheet: Identifiable {
        case new
        case edit(PostProcessRule)
        var id: String {
            switch self {
            case .new: return "new"
            case .edit(let rule): return rule.id.uuidString
            }
        }
    }

    var body: some View {
        let rules = model.settings.postProcessRules
        VStack(alignment: .leading, spacing: 8) {
            List(selection: $selection) {
                ForEach(rules.allRules) { rule in
                    let pinned = rule.id == PostProcessRules.builtInUnrarID
                    row(for: rule, pinned: pinned)
                        .tag(rule.id)
                        .moveDisabled(pinned)
                }
                .onMove { source, destination in
                    model.settings.postProcessRules.move(fromOffsets: source, toOffset: destination)
                }
            }
            // Double-click and Return edit; right-click offers Edit and Delete.
            .contextMenu(forSelectionType: UUID.self) { ids in
                if let id = ids.first, ids.count == 1, rules.canEdit(id) {
                    Button("Edit…") { edit(id) }
                    Button("Delete") { delete(id) }
                }
            } primaryAction: { ids in
                if let id = ids.first, ids.count == 1 { edit(id) }
            }
            .onDeleteCommand { deleteSelection() }
            .frame(minHeight: 200)
            .border(.separator)
            .accessibilityLabel("Post-processing rules")

            // The lock on the pinned row read as "locked out / disabled" to a first-time
            // user (r/macapps report, 2026-07) — say what it means where it can be seen.
            Label {
                Text(
                    "The built-in Unrar rule is part of ModernPAR: it always runs last, after your own rules, and cannot be edited or removed. It is not disabled."
                )
            } icon: {
                Image(systemName: "lock.fill")
                    .accessibilityHidden(true)
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Button("New Rule…") { sheet = .new }
                Button("Edit…") {
                    if let id = selection { edit(id) }
                }
                .disabled(selectedEditableRule == nil)
                Button("Delete") { deleteSelection() }
                    .disabled(selectedEditableRule == nil)

                Divider().frame(height: 16)

                Button {
                    if let id = selection { model.settings.postProcessRules.moveUp(id) }
                } label: {
                    Image(systemName: "chevron.up")
                }
                .accessibilityLabel("Move Rule Up")
                .help("Move the selected rule up")
                .disabled(!canMoveSelection(up: true))
                Button {
                    if let id = selection { model.settings.postProcessRules.moveDown(id) }
                } label: {
                    Image(systemName: "chevron.down")
                }
                .accessibilityLabel("Move Rule Down")
                .help("Move the selected rule down")
                .disabled(!canMoveSelection(up: false))

                Spacer()

                Button("Restore Defaults…") { confirmingDefaults = true }
            }
            .controlSize(.small)
        }
        .sheet(item: $sheet) { mode in
            switch mode {
            case .new:
                RuleEditSheet(rule: nil) { model.settings.postProcessRules.upsert($0) }
            case .edit(let rule):
                RuleEditSheet(rule: rule) { model.settings.postProcessRules.upsert($0) }
            }
        }
        .alert("Restore the default rules?", isPresented: $confirmingDefaults) {
            Button("Restore Defaults", role: .destructive) {
                model.settings.postProcessRules = .standard
                selection = nil
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("All rules are replaced with the standard ones, and your own rules are removed.")
        }
    }

    /// Opens the rule sheet for an editable rule; the pinned rule has none.
    private func edit(_ id: UUID) {
        guard let rule = model.settings.postProcessRules.rules.first(where: { $0.id == id })
        else { return }
        sheet = .edit(rule)
    }

    /// Deletes an editable rule, as the Delete button always has: without asking.
    private func delete(_ id: UUID) {
        guard model.settings.postProcessRules.canEdit(id) else { return }
        model.settings.postProcessRules.delete(id)
        if selection == id { selection = nil }
    }

    private func deleteSelection() {
        if let id = selection { delete(id) }
    }

    private func row(for rule: PostProcessRule, pinned: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(rule.name)
                Text("\(rule.pattern)  —  \(Self.summary(of: rule.action))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if pinned {
                Image(systemName: "lock.fill")
                    .foregroundStyle(.tertiary)
                    .help("The built-in Unrar rule is always last and cannot be changed.")
                    .accessibilityLabel("Built in, always last, cannot be changed")
            }
        }
        .padding(.vertical, 2)
        // One element per rule: name, pattern and action, and the lock's meaning.
        .accessibilityElement(children: .combine)
    }

    private var selectedEditableRule: PostProcessRule? {
        guard let id = selection else { return nil }
        return model.settings.postProcessRules.rules.first { $0.id == id }
    }

    private func canMoveSelection(up: Bool) -> Bool {
        let rules = model.settings.postProcessRules.rules
        guard let id = selection, let index = rules.firstIndex(where: { $0.id == id }) else {
            return false
        }
        return up ? index > 0 : index < rules.count - 1
    }

    /// The pattern syntax under the rule sheet's pattern field, as the matcher reads it.
    static let patternHelp =
        "Wildcards * and ? are allowed, and [ ] for any one of a set of characters. Case is ignored."

    static func summary(of action: PostProcessRule.Action) -> String {
        switch action {
        case .builtInUnrar: return "Extract with built-in Unrar"
        case .builtInUnzip: return "Extract with built-in Unzip"
        case .builtIn7z: return "Extract with built-in 7-Zip"
        case .openInFinder: return "Open in Finder"
        case .openWithApp(_, let appName): return "Open with \(appName)"
        }
    }
}

/// The New/Edit rule sheet: description, trigger pattern, and the action — the original's
/// EditRule.nib minus the dropped Terminal action. (doc-01 §4.2)
private struct RuleEditSheet: View {
    @Environment(\.dismiss) private var dismiss
    let rule: PostProcessRule?
    let onSave: (PostProcessRule) -> Void

    private enum ActionKind: Hashable {
        case unzip, sevenZip, unrar, finder, app
    }
    @State private var name: String
    @State private var pattern: String
    @State private var kind: ActionKind
    @State private var appPath: String
    @State private var appName: String

    init(rule: PostProcessRule?, onSave: @escaping (PostProcessRule) -> Void) {
        self.rule = rule
        self.onSave = onSave
        _name = State(initialValue: rule?.name ?? "")
        _pattern = State(initialValue: rule?.pattern ?? "")
        switch rule?.action {
        case .builtInUnrar: _kind = State(initialValue: .unrar)
        case .builtIn7z: _kind = State(initialValue: .sevenZip)
        case .openInFinder: _kind = State(initialValue: .finder)
        case .openWithApp(let path, let app):
            _kind = State(initialValue: .app)
            _appPath = State(initialValue: path)
            _appName = State(initialValue: app)
            _name = State(initialValue: rule?.name ?? "")
            _pattern = State(initialValue: rule?.pattern ?? "")
            return
        case .builtInUnzip, nil: _kind = State(initialValue: .unzip)
        }
        _appPath = State(initialValue: "")
        _appName = State(initialValue: "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(rule == nil ? "New Rule" : "Edit Rule")
                .font(.headline)
            Form {
                TextField("Description:", text: $name, prompt: Text("Unrar TV episodes"))
                TextField("File name pattern:", text: $pattern, prompt: Text("*.rar"))
                // What `PostProcessRule.matches` does: fnmatch with case folding.
                Text(RuleEditorView.patternHelp)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("Action:", selection: $kind) {
                    Text("Extract with built-in Unzip").tag(ActionKind.unzip)
                    Text("Extract with built-in 7-Zip").tag(ActionKind.sevenZip)
                    Text("Extract with built-in Unrar").tag(ActionKind.unrar)
                    Text("Open in Finder").tag(ActionKind.finder)
                    Text("Open with application").tag(ActionKind.app)
                }
                if kind == .app {
                    LabeledContent("Application:") {
                        HStack {
                            Text(appName.isEmpty ? "None selected" : appName)
                                .foregroundStyle(appName.isEmpty ? .secondary : .primary)
                            Button("Choose…") { chooseApp() }
                        }
                    }
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    onSave(builtRule())
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!isValid)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private var isValid: Bool {
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        let trimmedPattern = pattern.trimmingCharacters(in: .whitespaces)
        guard !trimmedName.isEmpty, !trimmedPattern.isEmpty else { return false }
        if kind == .app, appPath.isEmpty { return false }
        return true
    }

    private func builtRule() -> PostProcessRule {
        let action: PostProcessRule.Action
        switch kind {
        case .unzip: action = .builtInUnzip
        case .sevenZip: action = .builtIn7z
        case .unrar: action = .builtInUnrar
        case .finder: action = .openInFinder
        case .app: action = .openWithApp(appPath: appPath, appName: appName)
        }
        return PostProcessRule(
            id: rule?.id ?? UUID(),
            name: name.trimmingCharacters(in: .whitespaces),
            pattern: pattern.trimmingCharacters(in: .whitespaces),
            action: action)
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.message = "Choose the application that will open the matched file."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        appPath = url.path
        appName = FileManager.default.displayName(atPath: url.path)
    }
}
