import Foundation
import Testing

@testable import ModernPARCore

/// A drop of several items on a set window is planned as a whole: each set once, folders
/// scanned for their sets, one question past the folder-open threshold, and a refusal past
/// the item limit. The paths are never read: `isDirectory` and the scan are given.
struct DropPlanTests {
    private let folder = URL(fileURLWithPath: "/Volumes/Downloads/show", isDirectory: true)
    private func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
    private let notDirectory: (URL) -> Bool = { _ in false }
    private let noScan: (URL) -> FolderSetScanner.Result = { _ in
        Issue.record("a file was scanned as a folder")
        return FolderSetScanner.Result()
    }

    private func items(_ urls: [URL]) -> [DropPlan.Item]? {
        try? DropPlan.make(urls, isDirectory: notDirectory, scan: noScan).get().items
    }

    @Test func aDataFileDraggedFirstDoesNotTakeTheSetsPlace() {
        #expect(
            items([file("episode.mkv"), file("show.vol00+01.par2"), file("show.par2")])
                == [.open(file("show.par2"))])
    }

    @Test func everySetAndArchiveDroppedOpens() {
        #expect(
            items([file("a.par2"), file("b.par2"), file("c.zip"), file("c.part1.rar")])
                == [file("a.par2"), file("b.par2"), file("c.zip"), file("c.part1.rar")].map {
                    .open($0)
                })
    }

    /// Nothing to verify or extract: the first item opens, so the window says why.
    @Test func aDropOfOtherFilesStillOpensTheFirst() {
        #expect(items([file("notes.txt"), file("b.txt")]) == [.open(file("notes.txt"))])
    }

    /// Up to the folder-open threshold the drop opens without a question; past it, once.
    @Test func manyItemsAskOnce() throws {
        let limit = FolderSetScanner.windowsWithoutAsking
        let few = try DropPlan.make(
            (0..<limit).map { file("s\($0).par2") }, isDirectory: notDirectory, scan: noScan
        ).get()
        #expect(!few.needsConfirmation)
        let many = try DropPlan.make(
            (0...limit).map { file("s\($0).par2") }, isDirectory: notDirectory, scan: noScan
        ).get()
        #expect(many.needsConfirmation)
        #expect(many.question.title == "Open \(limit + 1) Items?")
    }

    /// Past the item limit nothing opens, and the refusal says why.
    @Test func tooManyItemsAreRefusedWithAReason() {
        let count = FinderServiceRouting.maxItems + 1
        let result = DropPlan.make(
            (0..<count).map { file("f\($0).par2") }, isDirectory: notDirectory, scan: noScan)
        #expect(result == .failure(.tooManyItems(count)))
        if case .failure(let refusal) = result {
            #expect(refusal.message.contains("\(count.formatted()) were dropped"))
        }
    }

    /// Several dropped folders: their sets are counted together, in place of the folders,
    /// and one question covers them all; a folder with no set opens as it always has.
    @Test func droppedFoldersAreCountedTogether() throws {
        let a = folder.appendingPathComponent("a")
        let b = folder.appendingPathComponent("b")
        let empty = folder.appendingPathComponent("empty")
        let setsIn: [URL: [URL]] = [
            a: (0..<6).map { a.appendingPathComponent("s\($0).par2") },
            b: (0..<6).map { b.appendingPathComponent("s\($0).par2") },
        ]
        let plan = try DropPlan.make(
            [a, file("x.zip"), b, empty],
            isDirectory: { setsIn[$0] != nil || $0 == empty },
            scan: { FolderSetScanner.Result(anchors: setsIn[$0] ?? []) }
        ).get()
        #expect(plan.items.count == 14)
        #expect(plan.items.first == .set(FolderOpenPlan.FoundSet(folder: a, anchor: setsIn[a]![0])))
        #expect(plan.items[6] == .open(file("x.zip")))
        #expect(plan.items.last == .open(empty))
        #expect(plan.needsConfirmation)
    }
}
