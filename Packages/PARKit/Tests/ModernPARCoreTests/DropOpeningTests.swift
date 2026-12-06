import Foundation
import Testing

@testable import ModernPARCore

/// What a planned drop opens and where: every item checked against the sets other windows
/// hold, the first into the window that took the drop when it is free, and a question that
/// counts what will actually open. The paths are never read.
@MainActor
struct DropOpeningTests {
    private let folder = URL(fileURLWithPath: "/Volumes/Downloads/show", isDirectory: true)
    private func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
    private let notDirectory: (URL) -> Bool = { _ in false }
    private func route(_ item: DropPlan.Item) -> SessionRoute? {
        SessionRoute(mode: .verifyRepair)
    }

    private func plan(_ items: [DropPlan.Item]) -> DropPlan { DropPlan(items: items) }

    private func opening(
        _ items: [DropPlan.Item], sets: OpeningSets = OpeningSets(), free: Bool = true,
        makeRoute: ((DropPlan.Item) -> SessionRoute?)? = nil
    ) -> DropOpening {
        DropOpening.make(
            plan(items), openingSets: sets, windowIsFree: free, isDirectory: notDirectory,
            makeRoute: makeRoute ?? route)
    }

    @Test func theFirstItemOpensHereWhenTheWindowIsFree() {
        let result = opening([.open(file("a.par2")), .open(file("b.par2"))])
        #expect(result.here == .open(file("a.par2")))
        #expect(result.elsewhere.map(\.item) == [.open(file("b.par2"))])
        #expect(result.windowCount == 2)
    }

    @Test func aBusyWindowSendsEveryItemElsewhere() {
        let result = opening([.open(file("a.par2")), .open(file("b.par2"))], free: false)
        #expect(result.here == nil)
        #expect(result.elsewhere.count == 2)
    }

    /// The first item included: a set another window holds opens nothing, here or anywhere,
    /// and that window is named to come forward. A set found in a dropped folder too.
    @Test func everyItemIsCheckedAgainstWhatOtherWindowsHold() {
        let sets = OpeningSets()
        let holder = UUID()
        sets.claim(file("a.par2"), owner: holder, isDirectory: notDirectory)
        let found = FolderOpenPlan.FoundSet(folder: folder, anchor: file("a.par2"))
        for first in [DropPlan.Item.open(file("a.par2")), .set(found)] {
            let result = opening([first, .open(file("b.par2"))], sets: sets)
            #expect(result.here == .open(file("b.par2")))
            #expect(result.elsewhere.isEmpty)
            #expect(result.heldBy == [holder])
            #expect(result.heldCount == 1)
        }
    }

    /// An item whose window cannot get a route opens nothing and is not counted.
    @Test func itemsWithoutARouteAreNotCounted() {
        let result = opening(
            [.open(file("a.par2")), .open(file("b.par2")), .open(file("c.par2"))],
            makeRoute: { $0 == .open(file("b.par2")) ? nil : SessionRoute(mode: .verifyRepair) })
        #expect(result.windowCount == 2)
        #expect(result.elsewhere.map(\.item) == [.open(file("c.par2"))])
    }

    /// The question counts what opens, and says whether this window shows the first.
    @Test func theQuestionCountsWhatOpens() {
        let limit = FolderSetScanner.windowsWithoutAsking
        let items = (0...limit).map { DropPlan.Item.open(file("s\($0).par2")) }
        #expect(!opening(Array(items.prefix(limit))).needsConfirmation)

        let sets = OpeningSets()
        sets.claim(file("s0.par2"), owner: UUID(), isDirectory: notDirectory)
        let free = opening(items + [.open(file("extra.par2"))], sets: sets)
        #expect(free.windowCount == limit + 1)
        #expect(free.needsConfirmation)
        #expect(free.question.title == "Open \(limit + 1) Windows?")
        #expect(free.question.message.contains("this one shows the first"))
        #expect(free.question.message.contains("1 more is already open in another window"))

        let busy = opening(items, free: false)
        #expect(
            busy.question.message.hasPrefix(
                "The items you dropped would open \(limit + 1) new windows"))
        #expect(!busy.question.message.contains("this one"))
    }

    /// Nothing left to open asks nothing.
    @Test func aDropOfHeldSetsAsksNothing() {
        let sets = OpeningSets()
        sets.claim(file("a.par2"), owner: UUID(), isDirectory: notDirectory)
        let result = opening([.open(file("a.vol00+01.par2"))], sets: sets)
        #expect(result.windowCount == 0)
        #expect(!result.needsConfirmation)
    }
}
