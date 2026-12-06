import Foundation
import ModernPARCore
import Testing

@testable import ArchiveKit

/// What Overwrite may replace when the extracted output is moved into place: never the folder
/// the archive is in (or one above it), never a volume of the set, and never anything when
/// the Trash refuses it.
struct PlacementSafetyTests {

    private let trash = ScratchTrash()

    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures")

    /// Multi-entry fixtures, so the output is a folder named after the archive.
    static let multiEntryFixtures = ["rar/rar5-crc.rar", "zip/plain.zip", "7z/lzma2.7z"]

    private func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("placement-safety-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func extractor(for archive: URL, trash: ExtractTrash) -> any ArchiveExtractor {
        // NSString's reading: URL gives a name like "...zip" no extension at all.
        switch (archive.lastPathComponent as NSString).pathExtension.lowercased() {
        case "zip": return ZipExtractor(trash: trash)
        case "7z": return SevenZipExtractor(trash: trash)
        default: return RARExtractor(trash: trash)
        }
    }

    private func run(
        _ archive: URL, destination: URL? = nil, conflicts: ConflictPolicy = .overwrite,
        trash: ExtractTrash? = nil
    ) async throws -> [EngineEvent] {
        let route = SessionRoute(
            mode: .extractArchive,
            folderBookmark: try? ScopedAccess.bookmark(for: archive.deletingLastPathComponent()),
            anchorBookmark: try ScopedAccess.bookmark(for: archive))
        let options =
            try destination.map {
                ExtractOptions(destination: .fixed(bookmark: try ScopedAccess.bookmark(for: $0)))
            } ?? ExtractOptions()
        var events: [EngineEvent] = []
        for await event in extractor(for: archive, trash: trash ?? self.trash.trash).extract(
            route, options: options, password: CountingPasswordProvider(nil),
            conflicts: AutoConflictResolver(conflicts))
        {
            events.append(event)
        }
        return events
    }

    private func placed(_ events: [EngineEvent]) -> URL? {
        for event in events {
            if case .extractionPlaced(let url) = event { return url }
        }
        return nil
    }

    private func succeeded(_ events: [EngineEvent]) -> Bool {
        if case .finished(.success) = events.last { return true }
        return false
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    private func stemOf(_ fixture: String) -> String {
        let name = (fixture as NSString).lastPathComponent
        return (name as NSString).deletingPathExtension
    }

    // MARK: - The archive's own folder

    /// With a fixed destination that is the parent of the archive's own folder, an output
    /// named like that folder never replaces it, whatever the conflict answer.
    @Test(arguments: multiEntryFixtures)
    func overwriteNeverReplacesTheFolderHoldingTheArchive(fixture: String) async throws {
        let destination = try scratch()
        defer { try? FileManager.default.removeItem(at: destination) }
        let source = Self.fixtures.appendingPathComponent(fixture)
        let home = destination.appendingPathComponent(stemOf(fixture), isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let archive = home.appendingPathComponent(source.lastPathComponent)
        try FileManager.default.copyItem(at: source, to: archive)
        let sentinel = home.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: sentinel)

        let events = try await run(archive, destination: destination)

        #expect(exists(archive))
        #expect(exists(sentinel))
        #expect(trash.trashedNames.isEmpty)
        #expect(succeeded(events))
        #expect(placed(events)?.lastPathComponent == "\(stemOf(fixture)) 2")
    }

    /// The same with the archive one folder further down: the output's name is a folder above
    /// the archive's, and replacing it would take the archive with it.
    @Test(arguments: multiEntryFixtures)
    func overwriteNeverReplacesAFolderAboveTheArchive(fixture: String) async throws {
        let destination = try scratch()
        defer { try? FileManager.default.removeItem(at: destination) }
        let source = Self.fixtures.appendingPathComponent(fixture)
        let outer = destination.appendingPathComponent(stemOf(fixture), isDirectory: true)
        let home = outer.appendingPathComponent("CD1", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let archive = home.appendingPathComponent(source.lastPathComponent)
        try FileManager.default.copyItem(at: source, to: archive)

        let events = try await run(archive, destination: destination)

        #expect(exists(archive))
        #expect(trash.trashedNames.isEmpty)
        #expect(placed(events)?.lastPathComponent == "\(stemOf(fixture)) 2")
    }

    /// Reached through a symlink, the archive's folder is still the archive's folder.
    @Test func overwriteNeverReplacesTheArchiveFolderThroughALink() async throws {
        let destination = try scratch()
        defer { try? FileManager.default.removeItem(at: destination) }
        let real = destination.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let archive = real.appendingPathComponent("rar5-crc.rar")
        try FileManager.default.copyItem(
            at: Self.fixtures.appendingPathComponent("rar/rar5-crc.rar"), to: archive)
        // destination/rar5-crc → destination/real: the output's name, pointing at the
        // archive's folder.
        try FileManager.default.createSymbolicLink(
            at: destination.appendingPathComponent("rar5-crc"), withDestinationURL: real)

        let events = try await run(archive, destination: destination)

        #expect(exists(archive))
        #expect(trash.trashedNames.isEmpty)
        #expect(placed(events)?.lastPathComponent == "rar5-crc 2")
    }

    /// An ordinary earlier output beside the archive is still replaced on Overwrite.
    @Test(arguments: multiEntryFixtures)
    func overwriteStillReplacesAnOrdinaryEarlierOutput(fixture: String) async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let archive = folder.appendingPathComponent((fixture as NSString).lastPathComponent)
        try FileManager.default.copyItem(
            at: Self.fixtures.appendingPathComponent(fixture), to: archive)
        let earlier = folder.appendingPathComponent(stemOf(fixture), isDirectory: true)
        try FileManager.default.createDirectory(at: earlier, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: earlier.appendingPathComponent("old.txt"))

        let events = try await run(archive)

        #expect(succeeded(events))
        #expect(placed(events)?.lastPathComponent == stemOf(fixture))
        #expect(!exists(earlier.appendingPathComponent("old.txt")))
        #expect(trash.trashedNames == [stemOf(fixture)])
    }

    // MARK: - A Trash that refuses

    /// Where the Trash cannot take the item Overwrite would replace (a volume without one),
    /// the item stays and the output is kept beside it under a new name — never deleted.
    @Test(arguments: multiEntryFixtures)
    func aTrashThatRefusesNeverLeadsToADeletion(fixture: String) async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let archive = folder.appendingPathComponent((fixture as NSString).lastPathComponent)
        try FileManager.default.copyItem(
            at: Self.fixtures.appendingPathComponent(fixture), to: archive)
        let earlier = folder.appendingPathComponent(stemOf(fixture), isDirectory: true)
        try FileManager.default.createDirectory(at: earlier, withIntermediateDirectories: true)
        let old = earlier.appendingPathComponent("old.txt")
        try Data("old".utf8).write(to: old)

        let events = try await run(archive, trash: .unavailable)

        #expect(exists(old), "the existing output must survive")
        #expect(succeeded(events))
        #expect(placed(events)?.lastPathComponent == "\(stemOf(fixture)) 2")
    }

    // MARK: - Overwrite, then a move that fails

    /// A Trash that takes the item, then locks the staging folder beside it, so the output
    /// cannot move in right after the existing item went. `knowsWhere` says whether it tells
    /// where the item went.
    private func trashThenBlock(knowsWhere: Bool) -> ExtractTrash {
        let scratch = trash
        return ExtractTrash { url in
            let landed = try scratch.trash(url)
            let folder = url.deletingLastPathComponent()
            for name in try FileManager.default.contentsOfDirectory(atPath: folder.path)
            where name.hasPrefix(ExtractPlacement.stagingPrefix) {
                chmod(folder.appendingPathComponent(name).path, 0o500)
            }
            return knowsWhere ? landed : nil
        }
    }

    private func failure(_ events: [EngineEvent]) -> String? {
        if case .finished(.failure(.engine(_, let message))) = events.last { return message }
        return nil
    }

    /// (Root moves into a read-only folder, so the move would not fail.)
    @Test(.enabled(if: getuid() != 0, "permissions do not stop root"))
    func anItemReplacedForAnOutputThatCannotMoveInIsPutBack() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let archive = folder.appendingPathComponent("stored.zip")
        try FileManager.default.copyItem(
            at: Self.fixtures.appendingPathComponent("zip/stored.zip"), to: archive)
        let existing = folder.appendingPathComponent("file1.txt")
        try Data("earlier\n".utf8).write(to: existing)

        let events = try await run(archive, trash: trashThenBlock(knowsWhere: true))
        let message = try #require(failure(events), "did not fail: \(events.suffix(3))")
        #expect(message.hasSuffix("The existing file1.txt was put back."))
        #expect(try String(contentsOf: existing, encoding: .utf8) == "earlier\n")
        let lines = events.compactMap { if case .logLine(let line) = $0 { line } else { nil } }
        #expect(!lines.contains { $0.hasPrefix("Replaced existing") })
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
                == ["file1.txt", "stored.zip"])
    }

    /// (Root moves into a read-only folder, so the move would not fail.)
    @Test(.enabled(if: getuid() != 0, "permissions do not stop root"))
    func anItemThatCannotBePutBackIsSaidToBeInTheTrash() async throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let archive = folder.appendingPathComponent("stored.zip")
        try FileManager.default.copyItem(
            at: Self.fixtures.appendingPathComponent("zip/stored.zip"), to: archive)
        try Data("earlier\n".utf8).write(to: folder.appendingPathComponent("file1.txt"))

        let events = try await run(archive, trash: trashThenBlock(knowsWhere: false))
        let message = try #require(failure(events), "did not fail: \(events.suffix(3))")
        #expect(message.hasSuffix("The existing file1.txt is in the Trash."))
        #expect(trash.trashedNames == ["file1.txt"])
    }

    // MARK: - Names made only of dots

    /// An archive whose name leaves "." or ".." as the output folder's name: the output never
    /// lands on (or replaces) the destination folder or the folder above it.
    /// (A volume name is the only way to get there: `name.partN.rar` keeps the part before
    /// `.partN`. A zip or 7z name made of dots has no extension at all, so its base name is
    /// the whole name.)
    @Test(arguments: ["..part1.rar", "...part1.rar", "...part01.rar"])
    func aNameOfDotsNeverTargetsTheDestinationOrItsParent(renamed: String) async throws {
        let fixture = "rar/rar5-crc.rar"
        let outer = try scratch()
        defer { try? FileManager.default.removeItem(at: outer) }
        let folder = outer.appendingPathComponent("downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let archive = folder.appendingPathComponent(renamed)
        try FileManager.default.copyItem(
            at: Self.fixtures.appendingPathComponent(fixture), to: archive)
        let sentinel = outer.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: sentinel)

        let events = try await run(archive)

        #expect(exists(archive))
        #expect(exists(sentinel))
        #expect(trash.trashedNames.isEmpty)
        let output = try #require(placed(events))
        #expect(
            output.deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL)
        #expect(!output.lastPathComponent.allSatisfy { $0 == "." })
    }

    @Test func anOutputFolderIsNeverNamedOnlyWithDots() {
        #expect(RARVolumes.baseName(for: URL(fileURLWithPath: "/d/..part1.rar")) == ".")
        #expect(RARVolumes.baseName(for: URL(fileURLWithPath: "/d/...part1.rar")) == "..")
        for name in ["", ".", "..", "...", "a/b", ExtractPlacement.stagingPrefix + "x"] {
            #expect(ExtractPlacement.outputFolderName(name) == "Extracted Files")
        }
        for name in ["Movie", ".hidden", "a..b", "..x"] {
            #expect(ExtractPlacement.outputFolderName(name) == name)
        }
    }
}
