import AppKit
import Testing

@testable import ModernPARUI

/// The archive password prompt: its title, the archive's whole name, a labelled field, and an
/// Extract button that waits for a password. Built, never run.
@MainActor
struct PasswordPromptTests {
    @Test func thePromptNamesTheArchiveInFull() {
        _ = NSApplication.shared
        let prompt = PasswordPrompt.make(archiveName: "locked.zip", previousAttemptFailed: false)
        #expect(prompt.alert.messageText == "Password Required")
        #expect(prompt.alert.informativeText.contains("“locked.zip”"))
        #expect(prompt.field.accessibilityLabel() == "Password")
        #expect(prompt.alert.buttons.map(\.title) == ["Extract", "Cancel"])
    }

    @Test func extractWaitsForAPassword() {
        _ = NSApplication.shared
        let prompt = PasswordPrompt.make(archiveName: "locked.zip", previousAttemptFailed: false)
        #expect(!prompt.extract.isEnabled)
        prompt.field.stringValue = "secret"
        prompt.gate.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: prompt.field))
        #expect(prompt.extract.isEnabled)
        prompt.field.stringValue = ""
        prompt.gate.controlTextDidChange(
            Notification(name: NSControl.textDidChangeNotification, object: prompt.field))
        #expect(!prompt.extract.isEnabled)
    }

    @Test func aRetryNamesTheArchiveInItsTitle() {
        _ = NSApplication.shared
        let prompt = PasswordPrompt.make(
            archiveName: "show.part01.rar", previousAttemptFailed: true)
        #expect(prompt.alert.messageText == "Wrong Password for “show.part01.rar”")
        #expect(!prompt.extract.isEnabled)
    }
}
