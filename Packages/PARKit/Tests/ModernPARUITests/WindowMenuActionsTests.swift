import Testing

@testable import ModernPARUI

/// The menu items for what used to be toolbar-only: View ▸ Show Log / Hide Log, Operation ▸
/// Extract and Operation ▸ Add Files… run the same action as the window's toolbar button.
struct WindowMenuActionsTests {
    @Test func theLogItemSaysWhatItWillDoAndTogglesThePane() {
        var toggles = 0
        let shown = LogPaneToggle(isShown: true) { toggles += 1 }
        #expect(shown.title == "Hide Log")
        shown.perform()
        #expect(toggles == 1)
        #expect(LogPaneToggle(isShown: false) {}.title == "Show Log")
    }

    @Test func anAvailableCommandRuns() {
        var runs = 0
        let action = WindowCommandAction(isEnabled: true) { runs += 1 }
        action.perform()
        #expect(runs == 1)
    }

    @Test func anUnavailableCommandDoesNothing() {
        var runs = 0
        let action = WindowCommandAction(isEnabled: false) { runs += 1 }
        action.perform()
        #expect(runs == 0)
    }

    @Test func theNewItemsAreNamedAsTheButtonsAre() {
        #expect(MenuTitles.extract == "Extract")
        #expect(MenuTitles.addFiles == "Add Files…")
    }
}
