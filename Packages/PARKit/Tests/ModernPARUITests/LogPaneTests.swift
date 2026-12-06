import CoreGraphics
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

/// The Log opens at its own height and the content above takes the rest: a taller window
/// gives its extra height to the file list, and the list keeps four rows whatever the drag.
struct LogSplitLayoutTests {
    private let list = LogSplitLayout.fileListMinimum

    @Test func theLogOpensAt160PointsAndTheListTakesTheRest() {
        // A default window's split area, about 370 points.
        let log = LogSplitLayout.logHeight(wanted: 160, available: 370, contentMinimum: list)
        #expect(log == 160)
        #expect(370 - log - LogSplitLayout.dividerHeight > 200)
    }

    @Test func aTallerWindowGivesItsHeightToTheList() {
        let short = LogSplitLayout.logHeight(wanted: 160, available: 370, contentMinimum: list)
        let tall = LogSplitLayout.logHeight(wanted: 160, available: 900, contentMinimum: list)
        #expect(short == tall)
    }

    @Test func draggingTheLogUpStopsAtTheListsMinimum() {
        let log = LogSplitLayout.logHeight(wanted: 1000, available: 370, contentMinimum: list)
        #expect(log == 370 - list - LogSplitLayout.dividerHeight)
    }

    @Test func theLogNeverGoesBelowItsMinimum() {
        #expect(
            LogSplitLayout.logHeight(wanted: 10, available: 370, contentMinimum: list)
                == LogSplitLayout.minimumLogHeight)
        // A window too short for both: the Log keeps its minimum, the content gives way.
        #expect(
            LogSplitLayout.logHeight(wanted: 160, available: 150, contentMinimum: list)
                == LogSplitLayout.minimumLogHeight)
    }

    @Test func aCreateWindowGrowsByWhatTheFormAndTheLogLack() {
        // Form and summary need 380 of the 400 points there are: the Log's 166 are lacking,
        // less the 20 left over.
        #expect(
            LogSplitLayout.shortfall(wanted: 160, available: 400, contentMinimum: 380) == 146)
        #expect(LogSplitLayout.shortfall(wanted: 160, available: 700, contentMinimum: 380) == 0)
    }

    @Test func aGrownWindowKeepsItsTopEdgeWhileTheScreenAllows() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let window = CGRect(x: 100, y: 300, width: 700, height: 480)
        let grown = WindowGrowth.frame(growing: window, by: 146, within: screen)
        #expect(grown.maxY == window.maxY)
        #expect(grown.height == 626)
    }

    @Test func aGrownWindowStaysOnTheScreen() {
        let screen = CGRect(x: 0, y: 25, width: 1440, height: 875)
        let low = CGRect(x: 100, y: 50, width: 700, height: 480)
        let grown = WindowGrowth.frame(growing: low, by: 146, within: screen)
        #expect(grown.minY == screen.minY)
        #expect(grown.height == 626)
        let huge = WindowGrowth.frame(growing: low, by: 2000, within: screen)
        #expect(huge.height == screen.height)
        #expect(huge.minY == screen.minY)
    }
}
