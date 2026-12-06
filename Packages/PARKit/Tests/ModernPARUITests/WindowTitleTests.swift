import Foundation
import Testing

@testable import ModernPARUI

/// A verify or extract window is titled with the name of what it has open.
struct WindowTitleTests {
    @Test func aWindowWithNothingOpenIsTitledWithTheAppName() {
        #expect(WindowTitle.make(opened: nil) == "ModernPAR")
    }

    @Test func aSetWindowIsTitledWithTheOpenedFile() {
        let url = URL(fileURLWithPath: "/Downloads/Holiday Photos/photos.vol03+04.par2")
        #expect(WindowTitle.make(opened: url) == "photos.vol03+04.par2")
    }

    @Test func aFolderOpenIsTitledWithTheFolder() {
        let url = URL(fileURLWithPath: "/Downloads/Holiday Photos", isDirectory: true)
        #expect(WindowTitle.make(opened: url) == "Holiday Photos")
    }

    @Test func anArchiveWindowIsTitledWithTheArchive() {
        let url = URL(fileURLWithPath: "/Downloads/release.part01.rar")
        #expect(WindowTitle.make(opened: url) == "release.part01.rar")
    }

    @Test func aChecksumFileWindowIsTitledWithTheChecksumFile() {
        #expect(WindowTitle.make(opened: URL(fileURLWithPath: "/tmp/files.sfv")) == "files.sfv")
    }
}
