import Foundation
import Par2Kit
import Testing

@testable import ModernPARCore

/// Opening a folder finds every set in it and below it (v1.3): one file per set, nearest
/// first, within limits, never through a symbolic link, a package or a hidden folder.
struct FolderSetScannerTests {
    private func makeTree(_ files: [String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("setscan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for path in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
        }
        return root
    }

    private func relative(_ result: FolderSetScanner.Result, _ root: URL) -> [String] {
        let prefix = root.resolvingSymlinksInPath().path + "/"
        return result.anchors.map {
            String($0.resolvingSymlinksInPath().path.dropFirst(prefix.count))
        }
    }

    @Test func eachSetAppearsOnceAndPAR2ComesFirst() throws {
        let root = try makeTree([
            "show.vol00+01.par2", "show.par2", "show.vol01+02.par2", "old.par", "old.p01",
            "old.p02", "loose.rar", "checks.sfv", "film.mkv",
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let result = FolderSetScanner.scan(root, includingSubfolders: true)
        #expect(relative(result, root) == ["show.par2", "old.par"])
        #expect(result.limitNote == nil)
    }

    @Test func nestedSetsAreFoundNearestFirst() throws {
        let root = try makeTree([
            "Season 2/Disc B/deep.par2", "top.par2", "Season 2/s2.par2", "Season 10/s10.par2",
            "Season 1/s1.vol0+1.par2",
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(
            relative(FolderSetScanner.scan(root, includingSubfolders: true), root) == [
                "top.par2", "Season 1/s1.vol0+1.par2", "Season 2/s2.par2", "Season 10/s10.par2",
                "Season 2/Disc B/deep.par2",
            ])
        // With the setting off, only the folder itself.
        #expect(
            relative(FolderSetScanner.scan(root, includingSubfolders: false), root) == [
                "top.par2"
            ])
    }

    @Test func unicodeAndSpacesInFolderNames() throws {
        let root = try makeTree(["Ünïcode Földer/ä b.par2", "a b/c d/e.par"])
        defer { try? FileManager.default.removeItem(at: root) }
        let found = relative(FolderSetScanner.scan(root, includingSubfolders: true), root)
        #expect(found.count == 2)
        #expect(found.contains { $0.hasSuffix("e.par") })
        let unicode = "Ünïcode Földer/ä b.par2"
        #expect(found.contains { $0.precomposedStringWithCanonicalMapping == unicode })
    }

    @Test func theDepthLimitStopsAndSaysSo() throws {
        let root = try makeTree(["a.par2", "1/b.par2", "1/2/c.par2", "1/2/3/d.par2"])
        defer { try? FileManager.default.removeItem(at: root) }
        let result = FolderSetScanner.scan(
            root, includingSubfolders: true, limits: .init(maxDepth: 1))
        #expect(relative(result, root) == ["a.par2", "1/b.par2"])
        #expect(result.limitNote?.contains("1 folders deep") == true)
    }

    @Test func theFolderLimitStopsAndSaysSo() throws {
        let root = try makeTree(["a/x.par2", "b/y.par2", "c/z.par2"])
        defer { try? FileManager.default.removeItem(at: root) }
        let result = FolderSetScanner.scan(
            root, includingSubfolders: true, limits: .init(maxFolders: 3))
        #expect(relative(result, root) == ["a/x.par2", "b/y.par2"])
        #expect(result.limitNote?.contains("3 folders") == true)
    }

    @Test func theSetLimitStopsAndSaysSo() throws {
        let root = try makeTree(["a.par2", "b.par2", "c.par2", "sub/d.par2"])
        defer { try? FileManager.default.removeItem(at: root) }
        let result = FolderSetScanner.scan(
            root, includingSubfolders: true, limits: .init(maxSets: 2))
        #expect(relative(result, root) == ["a.par2", "b.par2"])
        #expect(result.limitNote?.contains("2 sets") == true)
    }

    @Test func theEntryLimitStopsAndSaysSo() throws {
        let root = try makeTree(["a.par2", "f1", "f2", "f3", "sub/b.par2"])
        defer { try? FileManager.default.removeItem(at: root) }
        let result = FolderSetScanner.scan(
            root, includingSubfolders: true, limits: .init(maxEntries: 3))
        #expect(relative(result, root) == ["a.par2"])
        #expect(result.limitNote?.contains("3 items") == true)
    }

    @Test func linksAreNeverFollowedSoALoopEnds() throws {
        let root = try makeTree(["here.par2"])
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = try makeTree(["away.par2"])
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("loop"), withDestinationURL: root)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("away"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("linked.par2"),
            withDestinationURL: outside.appendingPathComponent("away.par2"))
        let result = FolderSetScanner.scan(root, includingSubfolders: true)
        #expect(relative(result, root) == ["here.par2"])
        #expect(result.limitNote == nil)
    }

    @Test func hiddenFoldersHiddenFilesAndPackagesAreSkipped() throws {
        let root = try makeTree([
            ".hidden/a.par2", ".b.par2", "Tool.app/Contents/c.par2", "Seen/d.par2",
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(
            relative(FolderSetScanner.scan(root, includingSubfolders: true), root) == [
                "Seen/d.par2"
            ])
    }

    @Test func emptyFoldersFindNothing() throws {
        let root = try makeTree([])
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("a/b/c"), withIntermediateDirectories: true)
        let result = FolderSetScanner.scan(root, includingSubfolders: true)
        #expect(result.anchors.isEmpty)
        #expect(result.limitNote == nil)
    }

    @Test func aCancelledScanStopsAtTheNextFolder() async throws {
        let root = try makeTree(["a.par2", "sub/b.par2"])
        defer { try? FileManager.default.removeItem(at: root) }
        let result = await Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return FolderSetScanner.scan(root, includingSubfolders: true)
        }.value
        #expect(result.wasCancelled)
        #expect(result.anchors.isEmpty)
    }
}

/// Opening a folder in a window (v1.3): the nearest set opens there, the others are handed to
/// the window to open in their own, and a window opened for one of them shows only that set.
@MainActor
struct FolderOpenSessionTests {
    static let fixtures = Bundle.module.url(forResource: "Fixtures", withExtension: nil)!

    final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }
        func resume() {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume()
        }
    }

    /// Waits for the session to go idle through observation (no polling, no clock).
    private func waitUntilIdle(_ session: OperationSession) async {
        while session.isBusy {
            await withCheckedContinuation { continuation in
                let once = Once(continuation)
                let idle = withObservationTracking {
                    !session.isBusy
                } onChange: {
                    once.resume()
                }
                if idle { once.resume() }
            }
        }
    }

    /// root/
    ///   Movies/   the par2cmdline fixture set (set.par2 + volumes + data)
    ///   Old Set/  the PAR1 fixture set (archive.par + volumes + data)
    private func makeTree() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("folderopen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: Self.fixtures.appendingPathComponent("par2cmdline"),
            to: root.appendingPathComponent("Movies"))
        let old = root.appendingPathComponent("Old Set")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        for name in ["archive.par", "archive.p01", "archive.p02", "alpha.dat", "beta.dat"] {
            try FileManager.default.copyItem(
                at: Self.fixtures.appendingPathComponent("par1/\(name)"),
                to: old.appendingPathComponent(name))
        }
        return root
    }

    @Test func aFolderOfTwoSetsOpensTheFirstAndHandsOverTheOther() async throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = OperationSession()
        session.open(root, reportsOtherSets: true)
        await waitUntilIdle(session)

        #expect(session.parSet?.kind == .par2)
        #expect(session.anchorURL?.lastPathComponent == "set.par2")
        #expect(session.openedURL == root)
        #expect(session.otherSets.map(\.lastPathComponent) == ["archive.par"])
        #expect(session.otherSetsFound == 1)
        #expect(session.log.contains { $0.contains("holds 2 PAR sets") })
        // The folder is what was opened, so its access covers the set in its subfolder.
        #expect(!session.needsFolderGrant)
    }

    @Test func otherSetsAreHandedOverOnlyWhenAskedFor() async throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = OperationSession()
        session.open(root)
        await waitUntilIdle(session)
        #expect(session.parSet?.kind == .par2)
        #expect(session.otherSets.isEmpty)
        #expect(session.otherSetsFound == 0)
    }

    @Test func withSubfoldersOffAFolderHoldingNoSetItselfIsNotValid() async throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = OperationSession()
        session.open(root, includingSubfolders: false, reportsOtherSets: true)
        await waitUntilIdle(session)
        #expect(session.docStatus == .notValid)
        #expect(session.otherSets.isEmpty)
    }

    @Test func aWindowForOneOfTheSetsShowsThatSet() async throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = OperationSession()
        let anchor = root.appendingPathComponent("Old Set/archive.par")
        session.open(root, anchor: anchor, reportsOtherSets: true)
        await waitUntilIdle(session)
        #expect(session.parSet?.kind == .par1)
        #expect(session.anchorURL == anchor)
        #expect(session.openedURL == root)
        #expect(session.rows.map(\.name).sorted() == ["alpha.dat", "beta.dat"])
        // A fanned-out window never fans out again.
        #expect(session.otherSets.isEmpty)
    }

    @Test func aSetOutsideTheOpenedFolderIsRefused() async throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        // A sibling whose name merely starts with the folder's name is still outside it.
        let sibling = URL(fileURLWithPath: root.path + "-other")
        try FileManager.default.copyItem(
            at: Self.fixtures.appendingPathComponent("par2cmdline"), to: sibling)
        defer { try? FileManager.default.removeItem(at: sibling) }

        for anchor in [
            sibling.appendingPathComponent("set.par2"),
            root.appendingPathComponent("../\(sibling.lastPathComponent)/set.par2"),
        ] {
            let session = OperationSession()
            session.open(root, anchor: anchor)
            await waitUntilIdle(session)
            #expect(session.docStatus == .notValid, "\(anchor.path)")
            #expect(session.parSet == nil)
        }
    }

    /// root/Movies/set.par2 (+ data) and root/list.sfv at the top.
    private func makeTreeWithTopChecksumFile() throws -> URL {
        let root = try makeTree()
        try FileManager.default.removeItem(at: root.appendingPathComponent("Old Set"))
        try Data("file-a.bin 00000000\n".utf8).write(to: root.appendingPathComponent("list.sfv"))
        return root
    }

    @Test func aRestoredFolderWindowShowsTheSetItShowedBefore() async throws {
        let root = try makeTreeWithTopChecksumFile()
        defer { try? FileManager.default.removeItem(at: root) }
        let fresh = OperationSession()
        fresh.open(root, includingSubfolders: true, reportsOtherSets: true)
        await waitUntilIdle(fresh)
        #expect(fresh.anchorURL?.lastPathComponent == "set.par2")
        #expect(fresh.openedSetPath == "Movies/set.par2")

        // Restored with the setting off since: still the set it showed, not the .sfv.
        let restored = OperationSession()
        restored.reopen(folder: root, setPath: fresh.openedSetPath, includingSubfolders: false)
        await waitUntilIdle(restored)
        #expect(restored.parSet?.kind == .par2)
        #expect(restored.anchorURL?.standardizedFileURL == fresh.anchorURL?.standardizedFileURL)
        #expect(restored.openedSetPath == "Movies/set.par2")
    }

    @Test func aRestoredFolderWindowWithNoSavedSetTakesWhatAFreshOpenWould() async throws {
        let root = try makeTreeWithTopChecksumFile()
        defer { try? FileManager.default.removeItem(at: root) }
        let restored = OperationSession()
        restored.reopen(folder: root, setPath: nil, includingSubfolders: true)
        await waitUntilIdle(restored)
        #expect(restored.anchorURL?.lastPathComponent == "set.par2")
        #expect(restored.otherSets.isEmpty)
    }

    @Test func aPARSetTheScanReachesBeatsAChecksumFileAndSaysSo() async throws {
        let root = try makeTreeWithTopChecksumFile()
        defer { try? FileManager.default.removeItem(at: root) }
        let withSubfolders = OperationSession()
        withSubfolders.open(root, includingSubfolders: true)
        await waitUntilIdle(withSubfolders)
        #expect(withSubfolders.anchorURL?.lastPathComponent == "set.par2")
        #expect(withSubfolders.log.contains { $0.contains("“list.sfv” was not opened") })

        // With subfolders off the scan reaches no set, so the checksum file opens.
        let topOnly = OperationSession()
        topOnly.open(root, includingSubfolders: false)
        await waitUntilIdle(topOnly)
        #expect(topOnly.anchorURL?.lastPathComponent == "list.sfv")
        #expect(topOnly.openedSetPath == "list.sfv")
    }

    @Test func aRestoredWindowWhoseSetIsGoneShowsWhatTheFolderHoldsNow() async throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        // The PAR clean-up after a successful run: the set's PAR files are gone.
        let movies = root.appendingPathComponent("Movies")
        for name in try FileManager.default.contentsOfDirectory(atPath: movies.path)
        where name.hasSuffix(".par2") {
            try FileManager.default.removeItem(at: movies.appendingPathComponent(name))
        }
        let restored = OperationSession()
        restored.reopen(folder: root, setPath: "Movies/set.par2", includingSubfolders: true)
        await waitUntilIdle(restored)
        #expect(restored.docStatus != .notValid)
        #expect(restored.anchorURL?.lastPathComponent == "archive.par")
        #expect(restored.log.contains { $0.contains("“set.par2” is no longer in") })
        // Restoring never opens more windows.
        #expect(restored.otherSets.isEmpty)
        #expect(restored.otherSetsFound == 0)
    }

    @Test func aRestoredWindowWhoseSetWentToTheTrashFallsBackToo() async throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        // A fanned-out window's set bookmark follows the file into the Trash: outside the folder.
        let elsewhere = FileManager.default.temporaryDirectory
            .appendingPathComponent("trash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: elsewhere) }
        let moved = elsewhere.appendingPathComponent("archive.par")
        try FileManager.default.moveItem(
            at: root.appendingPathComponent("Old Set/archive.par"), to: moved)
        let restored = OperationSession()
        restored.reopen(folder: root, anchor: moved, includingSubfolders: true)
        await waitUntilIdle(restored)
        #expect(restored.anchorURL?.lastPathComponent == "set.par2")
        #expect(restored.parSet?.kind == .par2)
    }

    @Test func aRestoredWindowWhoseChecksumFileIsGoneFallsBack() async throws {
        let root = try makeTreeWithTopChecksumFile()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.removeItem(at: root.appendingPathComponent("list.sfv"))
        let restored = OperationSession()
        restored.reopen(folder: root, setPath: "list.sfv", includingSubfolders: true)
        await waitUntilIdle(restored)
        #expect(restored.anchorURL?.lastPathComponent == "set.par2")
    }

    @Test func aFreshWindowForAFoundSetThatVanishedDoesNotShowAnotherSet() async throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let anchor = root.appendingPathComponent("Old Set/archive.par")
        try FileManager.default.removeItem(at: anchor)
        let session = OperationSession()
        session.open(root, anchor: anchor)
        await waitUntilIdle(session)
        #expect(session.parSet == nil)
    }

    @Test func theRouteForAFoundSetCarriesTheFolderAndTheSet() throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let scratch = ScratchDefaults("folderopen")
        defer { scratch.removeAll() }
        let defaults = scratch.make()
        let model = AppModel(par2Engine: MockEngine(), settings: Settings(defaults: defaults))
        let anchor = root.appendingPathComponent("Old Set/archive.par")
        let route = try #require(model.makeRoute(openingSet: anchor, inFolder: root))

        #expect(route.mode == .verifyRepair)
        let folder = try ScopedAccess.resolve(try #require(route.folderBookmark))
        let set = try ScopedAccess.resolve(try #require(route.anchorBookmark))
        #expect(folder.url.resolvingSymlinksInPath().path == root.resolvingSymlinksInPath().path)
        #expect(set.url.resolvingSymlinksInPath().path == anchor.resolvingSymlinksInPath().path)
        // Minted this launch: the window auto-runs it (once).
        #expect(model.consumeFreshness(of: route.id))
        #expect(!model.consumeFreshness(of: route.id))
    }

    @Test func aRouteForAFolderThatIsGoneIsNotMade() throws {
        let scratch = ScratchDefaults("folderopen")
        defer { scratch.removeAll() }
        let defaults = scratch.make()
        let model = AppModel(par2Engine: MockEngine(), settings: Settings(defaults: defaults))
        let gone = FileManager.default.temporaryDirectory
            .appendingPathComponent("gone-\(UUID().uuidString)")
        #expect(
            model.makeRoute(openingSet: gone.appendingPathComponent("x.par2"), inFolder: gone)
                == nil)
    }
}
