import AppKit
import SwiftUI

/// The Log pane: what ModernPAR and its engines report during a run, shown or hidden from
/// the toolbar's Log button and View ▸ Show Log. It keeps the newest line in view; `LogSplit`
/// places it under the window's content with a divider the user can drag.
/// (ARCHITECTURE.md §7.2)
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

/// The window's content above the Log, which opens at a height of its own (160 points, or
/// where the user last dragged its divider) while the content takes everything else, so a
/// taller window gives its extra height to the content. The content keeps `contentMinimum`
/// whatever the drag; a window too short for both gives the Log only its minimum.
///
/// A split view sized the two panes by their contents instead, and gave a short file list
/// little more than its rows while the Log took the rest.
struct LogSplit<Content: View>: View {
    let showsLog: Bool
    let lines: [String]
    /// The height the content above must keep: four rows of a file list, or a create
    /// window's whole form.
    let contentMinimum: CGFloat
    /// Whether showing the Log makes the window taller when the content and the Log at its
    /// height do not both fit (a create window, whose form must stay in view).
    let growsWindow: Bool
    let content: Content

    @AppStorage private var storedHeight: Double
    /// The height while the divider is being dragged; stored when the drag ends.
    @State private var dragHeight: CGFloat?
    @State private var dragStart: CGFloat?
    @State private var available: CGFloat = 0
    @State private var window = WindowReference()

    init(
        showsLog: Bool, lines: [String], contentMinimum: CGFloat, growsWindow: Bool = false,
        heightKey: String, @ViewBuilder content: () -> Content
    ) {
        self.showsLog = showsLog
        self.lines = lines
        self.contentMinimum = contentMinimum
        self.growsWindow = growsWindow
        self.content = content()
        _storedHeight = AppStorage(wrappedValue: Double(LogSplitLayout.defaultLogHeight), heightKey)
    }

    var body: some View {
        VStack(spacing: 0) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if showsLog {
                LogDivider(adjust: { adjust(by: $0) })
                    .gesture(dragGesture)
                ParOutputPane(lines: lines)
                    .frame(height: logHeight)
            }
        }
        .onGeometryChange(for: CGFloat.self) {
            $0.size.height
        } action: { height in
            let firstMeasure = available == 0
            available = height
            if firstMeasure, showsLog { growWindowIfNeeded() }
        }
        .background(WindowReader(reference: window))
        .onChange(of: showsLog) { _, shown in
            if shown { growWindowIfNeeded() }
        }
    }

    private var logHeight: CGFloat {
        LogSplitLayout.logHeight(
            wanted: dragHeight ?? CGFloat(storedHeight), available: available,
            contentMinimum: contentMinimum)
    }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { value in
                let start = dragStart ?? logHeight
                dragStart = start
                dragHeight = LogSplitLayout.logHeight(
                    wanted: start - value.translation.height, available: available,
                    contentMinimum: contentMinimum)
            }
            .onEnded { _ in
                if let dragHeight { storedHeight = Double(dragHeight) }
                dragHeight = nil
                dragStart = nil
            }
    }

    /// VoiceOver's adjust (and the keyboard) on the divider: a step taller or shorter.
    private func adjust(by points: CGFloat) {
        storedHeight = Double(
            LogSplitLayout.logHeight(
                wanted: logHeight + points, available: available, contentMinimum: contentMinimum))
    }

    private func growWindowIfNeeded() {
        guard growsWindow, available > 0 else { return }
        let shortfall = LogSplitLayout.shortfall(
            wanted: CGFloat(storedHeight), available: available, contentMinimum: contentMinimum)
        window.growHeight(by: shortfall)
    }
}

/// How tall the Log is: the height wanted, but at least `minimumLogHeight`, and never so tall
/// that the content above loses its minimum.
enum LogSplitLayout {
    static let defaultLogHeight: CGFloat = 160
    static let minimumLogHeight: CGFloat = 60
    /// The divider's own height, between the content and the Log.
    static let dividerHeight: CGFloat = 6
    /// Four rows of a file list under its header row.
    static let fileListMinimum: CGFloat = 4 * 24 + 28

    static func logHeight(wanted: CGFloat, available: CGFloat, contentMinimum: CGFloat)
        -> CGFloat
    {
        let room = available - contentMinimum - dividerHeight
        return max(minimumLogHeight, min(wanted, room)).rounded()
    }

    /// How much taller the window must be for the content and the Log at its wanted height
    /// to fit; zero when they do.
    static func shortfall(wanted: CGFloat, available: CGFloat, contentMinimum: CGFloat)
        -> CGFloat
    {
        let needed = contentMinimum + dividerHeight + max(minimumLogHeight, wanted)
        return max(0, (needed - available).rounded(.up))
    }
}

/// A window made taller by some points: its top edge stays put and its bottom moves down,
/// as far as the screen allows; past the bottom of the screen it moves up instead, and it is
/// never taller than the screen.
enum WindowGrowth {
    static func frame(growing frame: CGRect, by points: CGFloat, within screen: CGRect)
        -> CGRect
    {
        var grown = frame
        grown.size.height = min(frame.height + points, screen.height)
        grown.origin.y = frame.maxY - grown.height
        if grown.minY < screen.minY { grown.origin.y = screen.minY }
        return grown
    }
}

/// The line above the Log, with room to grab it: drag it to make the Log taller or shorter.
private struct LogDivider: View {
    let adjust: (CGFloat) -> Void
    @State private var isPointerInside = false

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            Color.clear
        }
        .frame(height: LogSplitLayout.dividerHeight)
        .background(.background.secondary)
        .contentShape(Rectangle())
        .onHover { inside in
            guard inside != isPointerInside else { return }
            isPointerInside = inside
            if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
        }
        .onDisappear {
            if isPointerInside { NSCursor.pop() }
        }
        .accessibilityElement()
        .accessibilityLabel("Log divider")
        .accessibilityHint("Adjust to make the Log taller or shorter.")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: adjust(20)
            case .decrement: adjust(-20)
            @unknown default: break
            }
        }
    }
}
