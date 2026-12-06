import Foundation
import Testing

@testable import ModernPARCore

/// Resolving a fanned-out window's route starts security-scoped access twice; it must leave
/// only the folder's scope open, and none on a route it turns down.
struct SetInFolderRouteTests {
    private final class Scopes {
        var started: [URL] = []
        var stopped: [URL] = []
        var open: [URL] {
            var remaining = started
            for url in stopped {
                if let index = remaining.firstIndex(of: url) { remaining.remove(at: index) }
            }
            return remaining
        }
    }

    private let folder = URL(fileURLWithPath: "/virtual/folder")
    private let anchor = URL(fileURLWithPath: "/virtual/folder/sub/set.par2")

    private func route() -> SessionRoute {
        SessionRoute(
            mode: .verifyRepair, folderBookmark: Data("folder".utf8),
            anchorBookmark: Data("anchor".utf8))
    }

    private func resolve(
        _ scopes: Scopes, anchorFails: Bool = false
    ) -> (Data) throws -> (url: URL, isStale: Bool, didStart: Bool) {
        { data in
            let url = data == Data("folder".utf8) ? self.folder : self.anchor
            if url == self.anchor, anchorFails { throw CocoaError(.fileNoSuchFile) }
            scopes.started.append(url)
            return (url, false, true)
        }
    }

    @Test func onlyTheFolderScopeStaysOpen() throws {
        let scopes = Scopes()
        let found = try #require(
            route().resolveSetInFolder(
                resolve: resolve(scopes), isDirectory: { _ in true },
                stopAccessing: { scopes.stopped.append($0) }))
        #expect(found.folder == folder)
        #expect(found.anchor == anchor)
        #expect(found.folderScopeStarted)
        #expect(scopes.open == [folder])
    }

    @Test func aFolderThatIsNotAFolderLeavesNoScopeOpen() {
        let scopes = Scopes()
        let found = route().resolveSetInFolder(
            resolve: resolve(scopes), isDirectory: { _ in false },
            stopAccessing: { scopes.stopped.append($0) })
        #expect(found == nil)
        #expect(scopes.open.isEmpty)
    }

    @Test func aSetThatCannotBeResolvedLeavesNoScopeOpen() {
        let scopes = Scopes()
        let found = route().resolveSetInFolder(
            resolve: resolve(scopes, anchorFails: true), isDirectory: { _ in true },
            stopAccessing: { scopes.stopped.append($0) })
        #expect(found == nil)
        #expect(scopes.open.isEmpty)
    }

    @Test func otherRoutesAreNotResolvedAtAll() {
        let scopes = Scopes()
        var single = route()
        single.folderBookmark = nil
        #expect(
            single.resolveSetInFolder(
                resolve: resolve(scopes), isDirectory: { _ in true },
                stopAccessing: { scopes.stopped.append($0) }) == nil)
        #expect(scopes.started.isEmpty)
    }
}
