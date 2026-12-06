import Testing

@testable import ModernPARUI

/// The pane that shows a run's log is called "Log" wherever a user reads it.
struct LogPaneTests {
    @Test func thePaneIsCalledLog() {
        #expect(ParOutputPane.name == "Log")
    }

    @Test func theToggleSaysWhatItWillDo() {
        #expect(LogPaneTitles.toggle(isShown: true) == "Hide Log")
        #expect(LogPaneTitles.toggle(isShown: false) == "Show Log")
    }
}
