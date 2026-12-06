import Foundation
import Testing

@testable import ModernPARCore

/// Opening several files of one set from Finder opens one window. Finder's open reaches the
/// app in two pieces — the first file through a window's `onOpenURL`, the rest through the
/// app delegate — so the set a window took is remembered until its work ends.
@MainActor
struct OpeningSetsTests {
    private let folder = URL(fileURLWithPath: "/Volumes/Downloads/show", isDirectory: true)
    private func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
    private let notDirectory: (URL) -> Bool = { _ in false }

    @Test func oneOpenOfASetsFilesTakesItsIndexOnce() {
        let sets = OpeningSets()
        let admitted = sets.admit(
            [file("show.vol01+02.par2"), file("show.par2"), file("show.vol00+01.par2")],
            isDirectory: notDirectory)
        #expect(admitted == [file("show.par2")])
    }

    /// The first file and the rest arrive separately: the rest is left out while the window
    /// that took the first is still at work.
    @Test func theRestOfASplitOpenIsLeftOut() {
        let sets = OpeningSets()
        let window = UUID()
        let first = sets.admit([file("show.par2")], isDirectory: notDirectory)
        #expect(first == [file("show.par2")])
        sets.claim(file("show.par2"), owner: window, isDirectory: notDirectory)

        let rest = sets.admit(
            [file("show.vol00+01.par2"), file("show.vol01+02.par2")], isDirectory: notDirectory)
        #expect(rest.isEmpty)

        // Once that window's work is over, opening the set again opens it again.
        sets.release(owner: window)
        #expect(
            sets.admit([file("show.vol00+01.par2")], isDirectory: notDirectory)
                == [file("show.vol00+01.par2")])
    }

    @Test func severalPartsOfOneRARSetOpenOneWindow() {
        let sets = OpeningSets()
        let admitted = sets.admit(
            [file("movie.part2.rar"), file("movie.part1.rar"), file("movie.part10.rar")],
            isDirectory: notDirectory)
        #expect(admitted == [file("movie.part1.rar")])
        sets.claim(file("movie.part1.rar"), owner: UUID(), isDirectory: notDirectory)
        #expect(sets.admit([file("movie.part3.rar")], isDirectory: notDirectory).isEmpty)
    }

    /// Different sets, and files that belong to no set, open as before, in order.
    @Test func otherItemsOpenAsBefore() {
        let sets = OpeningSets()
        sets.claim(file("show.par2"), owner: UUID(), isDirectory: notDirectory)
        let admitted = sets.admit(
            [file("notes.txt"), file("other.par2"), file("show.vol00+01.par2"), file("a.zip")],
            isDirectory: notDirectory)
        #expect(admitted == [file("notes.txt"), file("other.par2"), file("a.zip")])
    }

    /// A claim belongs to one window: another window's release leaves it in place.
    @Test func aReleaseOnlyEndsItsOwnWindowsClaim() {
        let sets = OpeningSets()
        let first = UUID()
        sets.claim(file("show.par2"), owner: first, isDirectory: notDirectory)
        sets.release(owner: UUID())
        #expect(sets.admit([file("show.par2")], isDirectory: notDirectory).isEmpty)
        sets.release(owner: first)
        #expect(sets.admit([file("show.par2")], isDirectory: notDirectory) == [file("show.par2")])
    }

    @Test func collapsingKeepsWhatTheServiceWouldLeaveOut() {
        let collapsed = FinderServiceRouting.collapsingSets(
            [file("readme.nfo"), file("show.vol00+01.par2"), file("show.par2")],
            isDirectory: notDirectory)
        #expect(collapsed == [file("readme.nfo"), file("show.par2")])
    }

    // MARK: A left-out open brings its window forward

    @Test func aLeftOutSetNamesTheWindowHoldingIt() {
        let sets = OpeningSets()
        let window = UUID()
        sets.claim(file("show.par2"), owner: window, isDirectory: notDirectory)
        let sorted = sets.sort(
            [file("show.vol00+01.par2"), file("other.par2")], isDirectory: notDirectory)
        #expect(sorted.admitted == [file("other.par2")])
        #expect(sorted.heldBy == [window])
        #expect(sets.sort([file("other.par2")], isDirectory: notDirectory).heldBy.isEmpty)
    }

    @Test func theHoldingWindowIsBroughtForward() {
        let sets = OpeningSets()
        let window = UUID()
        var broughtForward: [UUID] = []
        sets.register(owner: window) { broughtForward.append(window) }
        sets.claim(file("show.par2"), owner: window, isDirectory: notDirectory)
        sets.bringForward(sets.sort([file("show.par2")], isDirectory: notDirectory).heldBy)
        #expect(broughtForward == [window])

        // A window that has left the screen is not called on.
        sets.unregister(owner: window)
        sets.bringForward([window])
        #expect(broughtForward == [window])
    }
}
