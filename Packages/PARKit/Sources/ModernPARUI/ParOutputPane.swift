import SwiftUI

/// The Log pane: what ModernPAR and its engines report during a run, shown or hidden from
/// the toolbar's Log button and View ▸ Show Log. It keeps the newest line in view, and it
/// sits below a divider the user can drag. (ARCHITECTURE.md §7.2)
public struct ParOutputPane: View {
    /// What the pane is called wherever a user reads it: the toolbar, the View menu, Help.
    public static let name = "Log"

    let lines: [String]
    public init(lines: [String]) { self.lines = lines }

    public var body: some View {
        ScrollView {
            Text(lines.joined(separator: "\n"))
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
        }
        // A run's outcome is its last line: start there, and stay there as lines arrive.
        .defaultScrollAnchor(.bottom)
        .frame(minHeight: 60, idealHeight: 160, maxHeight: .infinity)
        .background(.background.secondary)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Self.name)
    }
}

/// The toolbar button's help text and the View menu item's title for the Log pane.
enum LogPaneTitles {
    static func toggle(isShown: Bool) -> String {
        isShown ? "Hide \(ParOutputPane.name)" : "Show \(ParOutputPane.name)"
    }
}
