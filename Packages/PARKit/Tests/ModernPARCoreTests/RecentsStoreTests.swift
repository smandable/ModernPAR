import Foundation
import Testing

@testable import ModernPARCore

/// File ▸ Open Recent's list: newest first, one entry per place, at most ten, kept across
/// launches in the preferences.
@MainActor
struct RecentsStoreTests {
    private func item(_ path: String) -> RecentItem {
        RecentItem(
            displayName: (path as NSString).lastPathComponent, path: path, bookmark: Data([1]))
    }

    @Test func theNewestComesFirstAndAPlaceIsListedOnce() {
        let recents = RecentsStore()
        recents.add(item("/a/one.par2"))
        recents.add(item("/a/two.par2"))
        recents.add(item("/a/one.par2"))
        #expect(recents.items.map(\.path) == ["/a/one.par2", "/a/two.par2"])
    }

    @Test func theListKeepsTen() {
        let recents = RecentsStore()
        for index in 0..<15 { recents.add(item("/a/\(index).par2")) }
        #expect(recents.items.count == RecentsStore.limit)
        #expect(recents.items.first?.path == "/a/14.par2")
    }

    @Test func theListOutlivesALaunchAndClearMenuEmptiesIt() {
        let scratch = ScratchDefaults("modernpar-recents-tests")
        defer { scratch.removeAll() }
        let defaults = scratch.make()
        let first = RecentsStore(defaults: defaults)
        first.add(item("/a/one.par2"))
        #expect(RecentsStore(defaults: defaults).items.map(\.path) == ["/a/one.par2"])
        first.clear()
        #expect(RecentsStore(defaults: defaults).items.isEmpty)
    }

    @Test func withoutADomainNothingIsKept() {
        RecentsStore().add(item("/a/one.par2"))
        #expect(RecentsStore().items.isEmpty)
    }

    @Test func twoItemsOfOneNameAreToldApartByTheirFolders() {
        let recents = RecentsStore()
        recents.add(item("/dl/Show A/data.par2"))
        recents.add(item("/dl/Show B/data.par2"))
        recents.add(item("/dl/other.par2"))
        #expect(
            recents.items.map(recents.menuTitle) == [
                "other.par2", "data.par2 — Show B", "data.par2 — Show A",
            ])
    }

    @Test func recordingAFileKeepsABookmarkForIt() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("recents-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("show.par2")
        try Data([0]).write(to: file)
        let recents = RecentsStore()
        recents.record(file)
        let recorded = try #require(recents.items.first)
        #expect(recorded.displayName == "show.par2")
        let resolved = try ScopedAccess.resolve(recorded.bookmark)
        if resolved.didStart { resolved.url.stopAccessingSecurityScopedResource() }
        #expect(resolved.url.standardizedFileURL.path == file.standardizedFileURL.path)
    }
}
