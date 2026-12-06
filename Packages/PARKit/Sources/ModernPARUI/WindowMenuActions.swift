import SwiftUI

/// View ▸ Show Log / Hide Log: the key window's Log pane, shown or hidden as its toolbar
/// button does.
public struct LogPaneToggle {
    public let isShown: Bool
    private let toggle: () -> Void

    init(isShown: Bool, toggle: @escaping () -> Void) {
        self.isShown = isShown
        self.toggle = toggle
    }

    /// The menu item's title: what choosing it will do.
    public var title: String { LogPaneTitles.toggle(isShown: isShown) }

    public func perform() { toggle() }
}

/// A window command that is available only in some states: Operation ▸ Extract in an
/// archive window, Operation ▸ Add Files… in a create window. The toolbar button and the
/// menu item run the same action.
public struct WindowCommandAction {
    public let isEnabled: Bool
    private let run: () -> Void

    init(isEnabled: Bool, run: @escaping () -> Void) {
        self.isEnabled = isEnabled
        self.run = run
    }

    /// Runs the command, if it is available.
    public func perform() {
        guard isEnabled else { return }
        run()
    }
}

extension FocusedValues {
    @Entry public var logPaneToggle: LogPaneToggle?
    /// Extracts the archive the key window has open, again.
    @Entry public var extractAction: WindowCommandAction?
    /// Adds files to the key create window's set.
    @Entry public var addFilesAction: WindowCommandAction?
}
