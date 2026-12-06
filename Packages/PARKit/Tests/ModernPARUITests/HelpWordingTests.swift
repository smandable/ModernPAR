import Testing

@testable import ModernPARUI

/// Help uses the names the app shows: the menus, the Log, the Settings tabs, the file list's
/// columns, and none of the names they replaced.
struct HelpWordingTests {
    private var text: String {
        ([HelpView.introduction] + HelpView.sections.map { $0.title + "\n" + $0.body })
            .joined(separator: "\n")
            // The text wraps with a backslash at each line end; read it as one line.
            .replacingOccurrences(of: "\n", with: " ")
    }

    @Test func itNamesTodaysMenusPaneAndColumns() {
        for name in [
            "File ▸ New PAR2 Set", "New PAR1 Set", "File ▸ Open Recent", "Clear Menu",
            "Operation ▸ Verify and Repair", "Verify Only", "Operation ▸ Extract",
            "Operation ▸ Add Files…", "Operation ▸ Create Set", "Operation ▸ Run Post-Processing",
            "Edit ▸ Select Files with Problems", "View ▸ Show Log", "Blocks Needed",
            "Settings ▸ Post-Processing", "Settings ▸ PAR2 or PAR1", "Make a New Set…",
            "Restore Defaults…",
        ] {
            #expect(text.contains(name), "Help does not mention \(name)")
        }
    }

    @Test func itNoLongerUsesTheOldNames() {
        for old in [
            "Open and Repair", "Repair Again", "Apply Rule", "Select All Non-OK", "par Output",
            "PAR 2 Set", "PAR 1 Set", "Par 2", "Par 1", "Blocks needed",
            "Settings ▸ Post-processing", "cancelled", "Pnn", "parity volumes",
        ] {
            #expect(!text.contains(old), "Help still says \(old)")
        }
    }
}
