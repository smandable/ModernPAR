import Foundation
import Testing

@testable import ModernPARCore

/// Member paths a crafted `.par2` can name must never take the engine outside the set's root.
struct SetMemberPathsTests {
    private func makeTree() throws -> (root: URL, outside: URL, base: URL) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("memberpaths-\(UUID().uuidString)")
        let root = base.appendingPathComponent("root")
        let outside = base.appendingPathComponent("outside")
        for dir in [root.appendingPathComponent("sub dir"), outside] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return (root, outside, base)
    }

    @Test func plainSubfolderNamesAreAccepted() throws {
        let tree = try makeTree()
        defer { try? FileManager.default.removeItem(at: tree.base) }
        let names = ["a.bin", "sub dir/b.bin", "new folder/deep/c.bin", "%2E%2E/x", "%2Fabs"]
        #expect(SetMemberPaths.containmentProblem(names: names, root: tree.root) == nil)
    }

    @Test(arguments: ["", "..", ".", "sub/..", "a//b", "a/", "x/./y"])
    func dotAndEmptyComponentsAreRefused(name: String) throws {
        let tree = try makeTree()
        defer { try? FileManager.default.removeItem(at: tree.base) }
        #expect(SetMemberPaths.containmentProblem(names: [name], root: tree.root) != nil)
    }

    @Test func aFolderLinkLeadingOutIsRefused() throws {
        let tree = try makeTree()
        defer { try? FileManager.default.removeItem(at: tree.base) }
        try FileManager.default.createSymbolicLink(
            at: tree.root.appendingPathComponent("link"), withDestinationURL: tree.outside)
        #expect(
            SetMemberPaths.containmentProblem(names: ["link/x.bin"], root: tree.root)?
                .contains("symbolic link") == true)
    }

    @Test func aDanglingOrOutwardLinkAtTheMemberIsRefused() throws {
        let tree = try makeTree()
        defer { try? FileManager.default.removeItem(at: tree.base) }
        try FileManager.default.createSymbolicLink(
            at: tree.root.appendingPathComponent("dl"),
            withDestinationURL: tree.outside.appendingPathComponent("new.bin"))
        #expect(SetMemberPaths.containmentProblem(names: ["dl"], root: tree.root) != nil)
        try Data("v".utf8).write(to: tree.outside.appendingPathComponent("victim"))
        try FileManager.default.createSymbolicLink(
            at: tree.root.appendingPathComponent("fl"),
            withDestinationURL: tree.outside.appendingPathComponent("victim"))
        #expect(SetMemberPaths.containmentProblem(names: ["fl"], root: tree.root) != nil)
    }

    @Test func aLinkThatStaysInsideIsAccepted() throws {
        let tree = try makeTree()
        defer { try? FileManager.default.removeItem(at: tree.base) }
        try FileManager.default.createSymbolicLink(
            at: tree.root.appendingPathComponent("alias"),
            withDestinationURL: tree.root.appendingPathComponent("sub dir"))
        #expect(SetMemberPaths.containmentProblem(names: ["alias/x"], root: tree.root) == nil)
    }

    @Test func namesThatAreOneFileHereAreRefused() throws {
        let tree = try makeTree()
        defer { try? FileManager.default.removeItem(at: tree.base) }
        // Two Unicode spellings of one name collide on every macOS volume.
        let nfc = "caf\u{E9}.bin"
        let nfd = "cafe\u{301}.bin"
        #expect(SetMemberPaths.containmentProblem(names: [nfc, nfd], root: tree.root) != nil)
        #expect(
            SetMemberPaths.containmentProblem(names: ["a.bin", "a.bin"], root: tree.root) != nil)
    }

    @Test func memberFoldersAreTheRootAndRealSubfoldersOnly() throws {
        let tree = try makeTree()
        defer { try? FileManager.default.removeItem(at: tree.base) }
        try FileManager.default.createSymbolicLink(
            at: tree.root.appendingPathComponent("link"), withDestinationURL: tree.outside)
        let folders = SetMemberPaths.memberFolders(
            names: ["a", "sub dir/b", "sub dir/c", "link/x", "gone/y"], root: tree.root)
        #expect(folders.map(\.lastPathComponent) == ["root", "sub dir"])
    }

    @Test func showInFinderRefusesAMemberReachedThroughAnOutwardLink() throws {
        let tree = try makeTree()
        defer { try? FileManager.default.removeItem(at: tree.base) }
        try Data("v".utf8).write(to: tree.outside.appendingPathComponent("x"))
        try FileManager.default.createSymbolicLink(
            at: tree.root.appendingPathComponent("link"), withDestinationURL: tree.outside)
        #expect(SetMemberLocation.url(ofMember: "link/x", inSetFolder: tree.root) == nil)
        #expect(SetMemberLocation.url(ofMember: "sub dir/y", inSetFolder: tree.root) != nil)
    }
}
