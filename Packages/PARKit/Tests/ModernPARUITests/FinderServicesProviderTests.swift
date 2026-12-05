import AppKit
import Foundation
import Testing

@testable import ModernPARUI

/// The Finder services provider against a real (private, uniquely named) pasteboard, written
/// the way Finder writes a selection: one `public.file-url` item per file. (GitHub issue #1)
@MainActor
struct FinderServicesProviderTests {
    private func pasteboard(with urls: [URL]) -> NSPasteboard {
        let pasteboard = NSPasteboard.withUniqueName()
        pasteboard.clearContents()
        pasteboard.writeObjects(urls as [NSURL])
        return pasteboard
    }

    @Test func readsEveryFileURLOnThePasteboard() {
        let urls = [
            URL(fileURLWithPath: "/Volumes/Data/Show/Movie.par2"),
            URL(fileURLWithPath: "/Volumes/Data/Show/Name with spaces.rar"),
            URL(fileURLWithPath: "/Volumes/Data/Show/Season 1", isDirectory: true),
        ]
        let pasteboard = pasteboard(with: urls)
        defer { pasteboard.releaseGlobally() }
        #expect(FinderServicesProvider.fileURLs(on: pasteboard).map(\.path) == urls.map(\.path))
    }

    @Test func readsTheLegacyFilenamesType() {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let type = NSPasteboard.PasteboardType("NSFilenamesPboardType")
        pasteboard.declareTypes([type], owner: nil)
        pasteboard.setPropertyList(["/tmp/a.par2", "/tmp/b.zip"], forType: type)
        #expect(
            FinderServicesProvider.fileURLs(on: pasteboard).map(\.path) == [
                "/tmp/a.par2", "/tmp/b.zip",
            ])
    }

    @Test func servicesReportAnErrorForSelectionsTheyCannotHandle() {
        let provider = FinderServicesProvider()

        let textOnly = NSPasteboard.withUniqueName()
        defer { textOnly.releaseGlobally() }
        textOnly.clearContents()
        textOnly.setString("not a file", forType: .string)
        var error: NSString?
        provider.createPAR2SetWithModernPAR(textOnly, userData: nil, error: &error)
        #expect(error as String? == "ModernPAR received no files from the selection.")

        let plainFiles = pasteboard(with: [URL(fileURLWithPath: "/Volumes/Data/notes.txt")])
        defer { plainFiles.releaseGlobally() }
        error = nil
        provider.verifyWithModernPAR(plainFiles, userData: nil, error: &error)
        #expect(error?.contains("None of the selected items") == true)
    }

    /// Every `NSServices` entry in the app's Info.plist names a selector the provider
    /// implements, through the app's port, with a default menu title and file send types — a
    /// rename on either side silently removes the menu item.
    @Test func infoPlistServicesMatchTheProvider() throws {
        let plistURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // ModernPARUITests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // PARKit
            .deletingLastPathComponent()  // Packages
            .deletingLastPathComponent()  // repo root
            .appendingPathComponent("App/Info.plist")
        let plist = try #require(
            PropertyListSerialization.propertyList(
                from: Data(contentsOf: plistURL), format: nil) as? [String: Any])
        let services = try #require(plist["NSServices"] as? [[String: Any]])
        #expect(services.count == 2)
        let provider = FinderServicesProvider()
        for service in services {
            let message = try #require(service["NSMessage"] as? String)
            #expect(provider.responds(to: NSSelectorFromString("\(message):userData:error:")))
            #expect(service["NSPortName"] as? String == plist["CFBundleName"] as? String)
            #expect((service["NSMenuItem"] as? [String: String])?["default"]?.isEmpty == false)
            #expect((service["NSSendFileTypes"] as? [String])?.isEmpty == false)
            #expect(service["NSRequiredContext"] != nil)
        }
    }
}
