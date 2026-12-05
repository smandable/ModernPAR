import Foundation
import Par2Kit
import Testing

@testable import ModernPARCore

/// The Finder services' routing (GitHub issue #1): which selected items "Verify or Extract
/// with ModernPAR" opens, how volumes of one set collapse, what "Create PAR2 Set" stages, the
/// pasteboard value parsing, and the create hand-off into a window.
@MainActor
struct FinderServiceRoutingTests {
    private static let folder = URL(
        fileURLWithPath: "/Volumes/Data/Downloads/Show", isDirectory: true)

    private func file(_ name: String, in folder: URL = Self.folder) -> URL {
        folder.appendingPathComponent(name, isDirectory: false)
    }

    /// Routing without touching the disk: names ending in "/" are folders.
    private func targets(_ urls: [URL]) -> Result<[URL], FinderServiceRouting.Rejection> {
        FinderServiceRouting.verifyTargets(from: urls, isDirectory: { $0.hasDirectoryPath })
    }

    private func names(_ result: Result<[URL], FinderServiceRouting.Rejection>) -> [String] {
        (try? result.get())?.map(\.lastPathComponent) ?? []
    }

    // MARK: - Verify routing

    @Test func verifyKeepsSetsArchivesAndFoldersAndDropsOtherFiles() {
        let folder = Self.folder.appendingPathComponent("Season 1", isDirectory: true)
        let result = targets([
            file("notes.txt"), file("Movie.par2"), file("Album.zip"), folder,
            file("Old.par"), file("Show.rar"), file("cover.jpg"),
        ])
        #expect(names(result) == ["Movie.par2", "Album.zip", "Season 1", "Old.par", "Show.rar"])
    }

    @Test func selectionWithNothingVerifiableIsRejected() {
        #expect(targets([file("a.txt"), file("b.mkv")]) == .failure(.nothingToVerify))
        #expect(targets([]) == .failure(.noFiles))
    }

    @Test func par2VolumesOfOneSetCollapseToTheIndex() {
        let result = targets([
            file("Movie.vol03+04.par2"), file("Movie.par2"), file("Movie.vol00+01.par2"),
            file("Movie.mkv"),
        ])
        #expect(names(result) == ["Movie.par2"])
    }

    @Test func par2VolumesWithoutTheIndexCollapseToTheLowestExponent() {
        let result = targets([
            file("Movie.vol07+08.par2"), file("Movie.vol01+02.par2"), file("Movie.VOL03+04.par2"),
        ])
        #expect(names(result) == ["Movie.vol01+02.par2"])
    }

    @Test func distinctSetsAndSameNamedSetsInOtherFoldersStaySeparate() {
        let other = URL(fileURLWithPath: "/Volumes/Data/Other", isDirectory: true)
        let result = targets([
            file("A.par2"), file("B.vol00+01.par2"), file("A.vol00+01.par2"),
            file("A.par2", in: other),
        ])
        let urls = (try? result.get()) ?? []
        #expect(urls == [file("A.par2"), file("B.vol00+01.par2"), file("A.par2", in: other)])
    }

    @Test func par1VolumesCollapseToTheParFile() {
        #expect(names(targets([file("Old.p02"), file("Old.par"), file("Old.p01")])) == ["Old.par"])
        #expect(names(targets([file("Old.p03"), file("Old.p01")])) == ["Old.p01"])
    }

    @Test func rarVolumesOfOneSetCollapseToTheFirstVolume() {
        #expect(
            names(
                targets([file("Show.part10.rar"), file("Show.part2.rar"), file("Show.part1.rar")]))
                == ["Show.part1.rar"])
        #expect(
            names(targets([file("Show.r01"), file("Show.rar"), file("Show.r00")])) == ["Show.rar"])
        #expect(
            names(targets([file("Show.part1.rar"), file("Other.part1.rar")]))
                == ["Show.part1.rar", "Other.part1.rar"])
    }

    @Test func duplicateItemsAreOpenedOnce() {
        let result = targets([file("Album.zip"), file("Album.zip"), file("./Album.zip")])
        #expect(names(result) == ["Album.zip"])
    }

    @Test func foldersAreDetectedOnDisk() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FinderServiceRouting-\(UUID().uuidString)")
        let sub = root.appendingPathComponent("Set")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // A file URL without a trailing slash: the default check reads the file system.
        let plain = URL(fileURLWithPath: sub.path, isDirectory: false)
        let result = FinderServiceRouting.verifyTargets(from: [plain])
        #expect((try? result.get()) == [plain])
    }

    // MARK: - Create routing

    @Test func createPassesTheWholeSelectionThroughMinusDuplicates() {
        let other = URL(fileURLWithPath: "/Volumes/Data/Other", isDirectory: true)
        let selection = [
            file("a.mkv"), file("Movie.par2"), file("a.mkv"), file("b.mkv", in: other),
            Self.folder.appendingPathComponent("Extras", isDirectory: true),
        ]
        let result = FinderServiceRouting.createSources(from: selection)
        #expect(
            (try? result.get())
                == [selection[0], selection[1], selection[3], selection[4]])
        #expect(FinderServiceRouting.createSources(from: []) == .failure(.noFiles))
    }

    /// The create service stages through `CreateModel.add`, so a selection spanning folders
    /// or holding a subfolder behaves exactly like dropping it.
    @Test func mixedCreateSelectionDegradesLikeADrop() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FinderServiceCreate-\(UUID().uuidString)")
        let other = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("a.bin")
        let b = root.appendingPathComponent("b.bin")
        let stray = other.appendingPathComponent("c.bin")
        for url in [a, b, stray] { try Data([1, 2, 3]).write(to: url) }

        let sources = try FinderServiceRouting.createSources(from: [a, stray, b]).get()
        let viaService = CreateModel()
        viaService.add(sources)
        let viaDrop = CreateModel()
        viaDrop.add([a, stray, b])

        // The three share `root`, so the set spans it with the stray's subfolder path.
        #expect(viaService.items.map(\.name) == ["a.bin", "b.bin", "other/c.bin"])
        #expect(viaService.items == viaDrop.items)
        #expect(viaService.lastRejection == viaDrop.lastRejection)

        // A selected folder: everything inside it, subfolders included.
        let folderPick = CreateModel()
        folderPick.add(try FinderServiceRouting.createSources(from: [root]).get())
        #expect(folderPick.items.map(\.name) == ["a.bin", "b.bin", "other/c.bin"])
        #expect(folderPick.lastRejection == nil)

        // PAR1 keeps one folder: the subfolder is skipped with a note.
        let par1 = CreateModel(kind: .par1)
        par1.add(try FinderServiceRouting.createSources(from: [root]).get())
        #expect(par1.items.map(\.name) == ["a.bin", "b.bin"])
        #expect(par1.lastRejection?.contains("subfolders were skipped") == true)
    }

    // MARK: - Pasteboard values

    @Test func fileURLsAreDedupedAndNonFileURLsIgnored() {
        let urls = FinderServiceRouting.fileURLs(
            [
                URL(fileURLWithPath: "/Volumes/Data/Show/Movie.par2"),
                URL(string: "https://example.com/Movie.par2")!,
                URL(fileURLWithPath: "/Volumes/Data/Show/With Space.rar"),
                URL(fileURLWithPath: "/Volumes/Data/Show/./Movie.par2"),
            ],
            legacyPaths: ["/ignored/when/urls/present"])
        #expect(
            urls.map(\.path) == [
                "/Volumes/Data/Show/Movie.par2", "/Volumes/Data/Show/With Space.rar",
            ])
    }

    @Test func legacyFilenamesAreTheFallback() {
        let urls = FinderServiceRouting.fileURLs(
            [], legacyPaths: ["/Volumes/Data/a.par2", "relative/b.par2", "/c d.zip"])
        #expect(urls.map(\.path) == ["/Volumes/Data/a.par2", "/c d.zip"])
        #expect(FinderServiceRouting.fileURLs([], legacyPaths: []).isEmpty)
    }

    /// Finder can hand over file-reference URLs (`file:///.file/id=…`), which carry no name
    /// or extension; routing must see the path. (Swift's `URL` resolves a reference string
    /// on creation, so the reference is built on the Objective-C side.)
    @Test func fileReferenceURLsResolveToPathsBeforeRouting() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FinderServiceRef-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let par2 = root.appendingPathComponent("Movie.par2")
        try Data([0]).write(to: par2)
        let reference = try #require(
            (par2 as NSURL).perform(NSSelectorFromString("fileReferenceURL"))?
                .takeUnretainedValue() as? NSURL)
        #expect(reference.isFileReferenceURL())
        #expect(reference.absoluteString?.hasPrefix("file:///.file/id=") == true)

        let referenceString = try #require(reference.absoluteString)
        let referenceURL = try #require(URL(string: referenceString))
        let urls = FinderServiceRouting.fileURLs([referenceURL], legacyPaths: [])
        #expect(urls.map(\.lastPathComponent) == ["Movie.par2"])
        let targets = try FinderServiceRouting.verifyTargets(from: urls).get()
        #expect(targets.map(\.lastPathComponent) == ["Movie.par2"])
    }

    // MARK: - Limits

    @Test func selectionsOverTheCapAreRefusedWithAClearMessage() {
        let tooMany = (0...FinderServiceRouting.maxItems).map { file("f\($0).par2") }
        #expect(targets(tooMany) == .failure(.tooManyItems(tooMany.count)))
        #expect(
            FinderServiceRouting.createSources(from: tooMany)
                == .failure(.tooManyItems(tooMany.count)))
        let message = FinderServiceRouting.Rejection.tooManyItems(tooMany.count).message
        #expect(message.contains("1,000") && message.contains("1,001"))

        let atCap = Array(tooMany.dropLast())
        #expect((try? FinderServiceRouting.createSources(from: atCap).get())?.count == atCap.count)
    }

    /// De-duplication is linear: a full-cap selection of volumes routes quickly.
    @Test func aFullCapSelectionRoutesQuickly() {
        let selection = (0..<FinderServiceRouting.maxItems).map {
            file("Set\($0 % 50).vol\($0)+1.par2")
        }
        let clock = ContinuousClock()
        var result: Result<[URL], FinderServiceRouting.Rejection>?
        let elapsed = clock.measure {
            result = targets(selection)
            _ = FinderServiceRouting.createSources(from: selection)
            _ = FinderServiceRouting.fileURLs(selection, legacyPaths: [])
        }
        #expect((try? result?.get())?.count == 50)
        // A loose budget for shared CI runners: it catches a return to per-pair path
        // standardization, not small slowdowns.
        #expect(elapsed < .seconds(5))
    }

    // MARK: - Hand-off

    @Test func createRouteStagesFilesForItsWindowExactlyOnce() {
        let model = AppModel(par2Engine: MockEngine())
        let sources = [file("a.mkv"), file("b.mkv")]
        let route = model.makeCreateRoute(staging: sources)
        #expect(route.mode == .createSet)
        #expect(route.createsPar1 == nil)
        #expect(route.anchorBookmark == nil && route.folderBookmark == nil)
        // Not a fresh auto-run route: a create window never auto-runs anything.
        #expect(!model.consumeFreshness(of: route.id))
        #expect(model.takeCreateSources(for: route.id) == sources)
        #expect(model.takeCreateSources(for: route.id).isEmpty)
    }

    @Test func closingACreateWindowDropsItsStagedFiles() {
        let model = AppModel(par2Engine: MockEngine())
        let id = UUID()
        model.createWindowAppeared(id)
        #expect(model.openCreateWindowIDs.contains(id))
        model.stageCreateSources([file("a.mkv")], for: id)
        model.createWindowDisappeared(id)
        #expect(!model.openCreateWindowIDs.contains(id))
        #expect(model.takeCreateSources(for: id).isEmpty)
        model.stageCreateSources([], for: id)
        #expect(model.pendingCreateSources[id] == nil)
    }
}
