import AppKit
import SwiftUI
import Testing

@testable import ModernPARCore
@testable import ModernPARUI

/// Each Settings tab has an explicit height, since a grouped form gives the window none of
/// its own. These keep every tab's content within its height, in the states that add rows,
/// so no tab scrolls or is cut short on a screen tall enough for it.
@MainActor
struct SettingsTabHeightTests {
    let scratch = ScratchDefaults("settings-tab-heights")

    /// The tab's content height at the tab width, as the Settings window would lay it out.
    private func contentHeight(_ tab: SettingsView.Tab, model: AppModel) -> CGFloat {
        _ = NSApplication.shared
        let host = NSHostingView(
            rootView: SettingsView(measuring: tab).environment(model)
                .frame(width: SettingsView.tabWidth))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: SettingsView.tabWidth, height: 2000),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        defer { window.close() }
        return host.fittingSize.height
    }

    private func check(
        _ settings: ModernPARCore.Settings, _ tabs: [SettingsView.Tab], _ state: String
    ) {
        let model = AppModel(par2Engine: SilentEngine(), settings: settings)
        for tab in tabs {
            let content = contentHeight(tab, model: model)
            let frame = SettingsView.height(of: tab, settings: settings)
            print("Settings tab \(tab) (\(state)): content \(content), frame \(frame)")
            #expect(content <= frame, "\(tab) (\(state)): content \(content) > frame \(frame)")
            // Not left half empty either.
            #expect(frame - content <= 60, "\(tab) (\(state)): \(frame - content) spare")
        }
    }

    @Test func everyTabFitsItsHeightAtTheDefaults() {
        defer { scratch.removeAll() }
        check(
            ModernPARCore.Settings(defaults: scratch.make()), SettingsView.Tab.allCases, "defaults")
    }

    @Test func extractionFitsWithItsFolderRow() {
        defer { scratch.removeAll() }
        let settings = ModernPARCore.Settings(defaults: scratch.make())
        settings.unrarDestinationChoice = .fixed
        check(settings, [.extraction], "fixed folder")
    }

    @Test func par2FitsWithAManualBlockSize() {
        defer { scratch.removeAll() }
        let settings = ModernPARCore.Settings(defaults: scratch.make())
        settings.par2BlockSizeAutomatic = false
        check(settings, [.par2], "manual block size")
    }
}

/// The tab view as a whole reports the selected tab's frame as its size, which is what a
/// Settings window resizes to when the user switches tabs.
@MainActor
struct SettingsWindowSizeTests {
    let scratch = ScratchDefaults("settings-window-size")

    @Test func theTabViewTakesTheSelectedTabsHeight() {
        _ = NSApplication.shared
        defer { scratch.removeAll() }
        let settings = ModernPARCore.Settings(defaults: scratch.make())
        let model = AppModel(par2Engine: SilentEngine(), settings: settings)
        var reported: [SettingsView.Tab: CGFloat] = [:]
        for tab in SettingsView.Tab.allCases {
            let controller = NSHostingController(
                rootView: AnyView(SettingsView(showing: tab).environment(model)))
            controller.sizingOptions = [.preferredContentSize]
            let window = NSWindow(contentViewController: controller)
            window.isReleasedWhenClosed = false
            controller.view.layoutSubtreeIfNeeded()
            reported[tab] = controller.preferredContentSize.height
            print("Settings window for \(tab): \(controller.preferredContentSize)")
            window.close()
        }
        // The tab bar adds the same amount to every tab; what is left is the tab's height.
        func shown(_ tab: SettingsView.Tab) -> CGFloat {
            SettingsView.capped(
                SettingsView.height(of: tab, settings: settings),
                screenHeight: NSScreen.main?.visibleFrame.height)
        }
        let chrome = reported[.basic]! - shown(.basic)
        for tab in SettingsView.Tab.allCases {
            let expected = shown(tab) + chrome
            #expect(abs(reported[tab]! - expected) < 1, "\(tab): \(reported[tab]!) vs \(expected)")
        }
    }

    /// On a screen too short for a tab, the tab is capped and scrolls.
    @Test func aTabTallerThanTheScreenIsCapped() {
        #expect(SettingsView.capped(706, screenHeight: 1_000) == 706)
        #expect(SettingsView.capped(706, screenHeight: 700) == 700 - SettingsView.windowChrome)
        #expect(SettingsView.capped(706, screenHeight: nil) == 706)
    }
}
