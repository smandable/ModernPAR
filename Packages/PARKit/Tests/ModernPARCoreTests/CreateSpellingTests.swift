import Foundation
import Testing

@testable import ModernPARCore

/// One folder reached under two spellings — through a symbolic link beside the real path,
/// or with its accented name composed one way and typed the other — stages each file once,
/// under one spelling, with the name it has in that folder.
@MainActor
struct CreateSpellingTests {

    private func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("create-spelling-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// `real/` holding a.bin and b.bin, and `link` → `real` beside it.
    private func linkedFolder() throws -> (base: URL, real: URL, link: URL) {
        let base = try scratch()
        let real = base.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try Data([1]).write(to: real.appendingPathComponent("a.bin"))
        try Data([2]).write(to: real.appendingPathComponent("b.bin"))
        let link = base.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        return (base, real, link)
    }

    @Test(arguments: [ParKind.par2, .par1])
    func filesAddedThroughALinkedFolderShareTheRealSpelling(kind: ParKind) throws {
        let (base, real, link) = try linkedFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let model = CreateModel(kind: kind)
        model.add([real.appendingPathComponent("a.bin")])
        model.add([link.appendingPathComponent("b.bin")])
        model.add([link.appendingPathComponent("a.bin")])  // the same file again

        #expect(model.items.map(\.relativePath) == ["a.bin", "b.bin"])
        #expect(model.notes.isEmpty)
        let realPath = try #require(SetMemberPaths.realPath(real.path))
        #expect(model.root?.path == realPath)
        #expect(model.items.allSatisfy { $0.url.deletingLastPathComponent().path == realPath })

        // The request names every file under the output's own spelling of the folder.
        let request = model.makeRequest(
            parFile: link.appendingPathComponent("set.par2"), folderBookmark: nil)
        #expect(request.files.map(\.lastPathComponent) == ["a.bin", "b.bin"])
        #expect(Set(request.files.map { $0.deletingLastPathComponent().path }).count == 1)
    }

    @Test(arguments: [ParKind.par2, .par1])
    func aFolderAddedUnderBothSpellingsStagesEachFileOnce(kind: ParKind) throws {
        let (base, real, link) = try linkedFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let model = CreateModel(kind: kind)
        model.add([link])
        model.add([real])
        #expect(model.items.map(\.relativePath) == ["a.bin", "b.bin"])
    }

    @Test(arguments: [ParKind.par2, .par1])
    func anAccentedFolderTypedTheOtherWayStagesEachFileOnce(kind: ParKind) throws {
        let base = try scratch()
        defer { try? FileManager.default.removeItem(at: base) }
        let composed = base.appendingPathComponent("caf\u{E9}", isDirectory: true)
        try FileManager.default.createDirectory(at: composed, withIntermediateDirectories: true)
        try Data([1]).write(to: composed.appendingPathComponent("a.bin"))
        try Data([2]).write(to: composed.appendingPathComponent("b.bin"))
        let decomposed = URL(
            fileURLWithPath: base.path + "/cafe\u{301}", isDirectory: true)

        let model = CreateModel(kind: kind)
        model.add([composed.appendingPathComponent("a.bin")])
        model.add([decomposed.appendingPathComponent("b.bin")])
        model.add([decomposed.appendingPathComponent("a.bin")])
        #expect(model.items.map(\.relativePath) == ["a.bin", "b.bin"])
        #expect(model.notes.isEmpty)
        #expect(
            Set(model.items.map { Array($0.url.deletingLastPathComponent().path.utf8) }).count == 1)
    }
}
