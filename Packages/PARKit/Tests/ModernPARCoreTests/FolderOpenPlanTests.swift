import Foundation
import Testing

@testable import ModernPARCore

/// One open action (a Finder selection, a Dock drop, a service call) counts its sets across
/// every folder in it, asks once, and opens each set once (v1.3).
struct FolderOpenPlanTests {
    private func makeTree(_ files: [String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("openplan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for path in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
        }
        return root
    }

    @Test func setsAreCountedAcrossEveryFolderOfTheAction() throws {
        // 12 folders of 3 sets each: no folder alone passes the limit, the action does.
        let root = try makeTree(
            (0..<12).flatMap { folder in (0..<3).map { "f\(folder)/s\($0).par2" } })
        defer { try? FileManager.default.removeItem(at: root) }
        let folders = (0..<12).map { root.appendingPathComponent("f\($0)") }
        let plan = FolderOpenPlan.make(folders, includingSubfolders: true)
        #expect(plan.sets.count == 36)
        #expect(plan.needsConfirmation)
        #expect(plan.question.title == "Open 36 PAR Sets?")
        #expect(plan.plainOpens.isEmpty)
    }

    @Test func aFewSetsOpenWithoutAsking() throws {
        let root = try makeTree(["a/x.par2", "b/y.par"])
        defer { try? FileManager.default.removeItem(at: root) }
        let plan = FolderOpenPlan.make(
            [root.appendingPathComponent("a"), root.appendingPathComponent("b")],
            includingSubfolders: true)
        #expect(plan.sets.map(\.anchor.lastPathComponent) == ["x.par2", "y.par"])
        #expect(!plan.needsConfirmation)
    }

    @Test func aFolderAndItsOwnSubfolderOpenEachSetOnce() throws {
        let root = try makeTree(["top.par2", "sub/inner.par2", "sub/inner.vol0+1.par2"])
        defer { try? FileManager.default.removeItem(at: root) }
        let sub = root.appendingPathComponent("sub")
        for order in [[root, sub], [sub, root]] {
            let plan = FolderOpenPlan.make(order, includingSubfolders: true)
            #expect(
                plan.sets.map(\.anchor.lastPathComponent).sorted() == ["inner.par2", "top.par2"],
                "\(order.map(\.lastPathComponent))")
        }
    }

    @Test func aSelectedVolumeOfASetAFolderBringsIsNotOpenedAgain() throws {
        let root = try makeTree(["sub/inner.par2", "sub/inner.vol0+1.par2", "loose.rar"])
        defer { try? FileManager.default.removeItem(at: root) }
        let volume = root.appendingPathComponent("sub/inner.vol0+1.par2")
        let rar = root.appendingPathComponent("loose.rar")
        let plan = FolderOpenPlan.make([volume, root, rar], includingSubfolders: true)
        #expect(plan.sets.map(\.anchor.lastPathComponent) == ["inner.par2"])
        #expect(plan.plainOpens == [rar])
    }

    @Test func aFolderWithNoSetOpensAsBeforeInItsPlace() throws {
        let root = try makeTree(["sets/a.par2", "sums/list.sfv"])
        defer { try? FileManager.default.removeItem(at: root) }
        let sums = root.appendingPathComponent("sums")
        let file = root.appendingPathComponent("sums/list.sfv")
        let plan = FolderOpenPlan.make(
            [file, root.appendingPathComponent("sets"), sums], includingSubfolders: false)
        #expect(plan.sets.count == 1)
        #expect(plan.plainOpens == [file, sums])
    }

    @Test func theActionStopsAtTheWindowCeilingAndSaysSo() {
        let folders = (0..<3).map { URL(fileURLWithPath: "/virtual/f\($0)") }
        let scan = { (folder: URL) -> FolderSetScanner.Result in
            var result = FolderSetScanner.Result()
            result.anchors = (0..<200).map { folder.appendingPathComponent("s\($0).par2") }
            return result
        }
        let plan = FolderOpenPlan.make(folders, isDirectory: { _ in true }, scan: scan)
        #expect(plan.sets.count == FolderOpenPlan.maxWindows)
        #expect(plan.setsLeftOut == 100)
        #expect(plan.needsConfirmation)
        #expect(plan.question.message.contains("Only the first 500 open"))
    }

    @Test func aScanThatStoppedEarlyIsAskedAboutEvenWithFewSets() {
        let scan = { (folder: URL) -> FolderSetScanner.Result in
            var result = FolderSetScanner.Result()
            result.anchors = [folder.appendingPathComponent("a.par2")]
            result.limitNote = "Stopped looking for sets after 5,000 folders in “f”."
            return result
        }
        let plan = FolderOpenPlan.make(
            [URL(fileURLWithPath: "/virtual/f")], isDirectory: { _ in true }, scan: scan)
        #expect(plan.needsConfirmation)
        #expect(plan.question.message.contains("5,000 folders"))
    }
}
