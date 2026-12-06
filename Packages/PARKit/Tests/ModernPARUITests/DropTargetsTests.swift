import Foundation
import ModernPARCore
import Testing

@testable import ModernPARUI

/// Dropping several items on a set window opens each of them, as opening them from Finder
/// would: one item per set, and a data file dragged along with a set does not take its place.
@MainActor
struct DropTargetsTests {
    private let folder = URL(fileURLWithPath: "/Volumes/Downloads/show", isDirectory: true)
    private func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
    private let notDirectory: (URL) -> Bool = { _ in false }

    @Test func aDataFileDraggedFirstDoesNotTakeTheSetsPlace() {
        #expect(
            SetWindow.dropTargets(
                [file("episode.mkv"), file("show.vol00+01.par2"), file("show.par2")],
                isDirectory: notDirectory) == [file("show.par2")])
    }

    @Test func everySetAndArchiveDroppedOpens() {
        #expect(
            SetWindow.dropTargets(
                [file("a.par2"), file("b.par2"), file("c.zip"), file("c.part1.rar")],
                isDirectory: notDirectory)
                == [file("a.par2"), file("b.par2"), file("c.zip"), file("c.part1.rar")])
    }

    /// Nothing to verify or extract: the first item opens, so the window says why.
    @Test func aDropOfOtherFilesStillOpensTheFirst() {
        #expect(
            SetWindow.dropTargets([file("notes.txt"), file("b.txt")], isDirectory: notDirectory)
                == [file("notes.txt")])
    }
}
