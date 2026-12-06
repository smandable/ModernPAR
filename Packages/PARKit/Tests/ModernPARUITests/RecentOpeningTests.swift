import Foundation
import Testing

@testable import ModernPARCore
@testable import ModernPARUI

/// Choosing an Open Recent item opens it through its saved bookmark, or, when it can no
/// longer be found, says so and takes it off the list.
@MainActor
struct RecentOpeningTests {
    private func scratchFile() throws -> (dir: URL, file: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("recentopen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("show.par2")
        try Data([0]).write(to: file)
        return (dir, file)
    }

    @Test func anItemThatIsThereOpens() throws {
        let (dir, file) = try scratchFile()
        defer { try? FileManager.default.removeItem(at: dir) }
        let recents = RecentsStore()
        recents.record(file)
        let item = try #require(recents.items.first)
        guard case .open(let url, _) = RecentOpening.resolve(item, in: recents) else {
            Issue.record("not opened")
            return
        }
        #expect(url.standardizedFileURL.path == file.standardizedFileURL.path)
        #expect(recents.items.count == 1)
    }

    @Test func anItemThatIsGoneSaysSoAndLeavesTheList() throws {
        let (dir, file) = try scratchFile()
        let recents = RecentsStore()
        recents.record(file)
        let item = try #require(recents.items.first)
        try FileManager.default.removeItem(at: dir)
        #expect(RecentOpening.resolve(item, in: recents) == .gone(name: "show.par2"))
        #expect(recents.items.isEmpty)
    }

    @Test func aBookmarkThatNoLongerResolvesIsGoneToo() {
        let recents = RecentsStore()
        recents.add(RecentItem(displayName: "old.par2", path: "/x/old.par2", bookmark: Data([9])))
        let item = recents.items[0]
        #expect(RecentOpening.resolve(item, in: recents) == .gone(name: "old.par2"))
        #expect(recents.items.isEmpty)
    }

    @Test func theAlertNamesTheItem() {
        #expect(RecentOpening.goneTitle("show.par2") == "“show.par2” can no longer be found.")
        #expect(RecentOpening.goneMessage.contains("removed from Open Recent"))
    }
}
