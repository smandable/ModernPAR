import Foundation
import Testing

@testable import ModernPARCore

/// The header's set facts when a set is opened before its folder can be listed: a sandboxed
/// open of one `.par2` reaches only that file, so the recovery volumes beside it are not
/// seen. The count is shown as unknown, never as 0, and the set is read again once a run
/// starts with the folder in reach.
@MainActor
struct SetFactsRefreshTests {
    static let fixtures = Bundle.module.url(forResource: "Fixtures", withExtension: nil)!
    static let source = fixtures.appendingPathComponent("par2cmdline")

    /// A folder holding the set's index and data files, without its recovery volumes.
    private func folderWithoutVolumes() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("set-facts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in try FileManager.default.contentsOfDirectory(atPath: Self.source.path)
        where !name.contains(".vol") {
            try FileManager.default.copyItem(
                at: Self.source.appendingPathComponent(name),
                to: folder.appendingPathComponent(name))
        }
        return folder
    }

    private func addVolumes(to folder: URL) throws {
        for name in try FileManager.default.contentsOfDirectory(atPath: Self.source.path)
        where name.contains(".vol") {
            try FileManager.default.copyItem(
                at: Self.source.appendingPathComponent(name),
                to: folder.appendingPathComponent(name))
        }
    }

    private func settle(until condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private let engine = ParFileCleanupTests.ScriptedEngine(events: [])

    @Test func aSetOpenedBeforeItsFolderIsReadableHasNoRecoveryFigureYet() async throws {
        let folder = try folderWithoutVolumes()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = OperationSession()
        session.folderIsReadable = { _ in false }
        session.open(folder.appendingPathComponent("set.par2"))
        try await settle { !session.isBusy }

        let set = try #require(session.parSet)
        #expect(!set.recoveryCountKnown)
        #expect(set.recoveryBlocksAvailable == 0)
    }

    @Test func theSetIsReadAgainWhenARunStartsWithTheFolderReadable() async throws {
        let folder = try folderWithoutVolumes()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = OperationSession()
        session.folderIsReadable = { _ in false }
        session.open(folder.appendingPathComponent("set.par2"))
        try await settle { !session.isBusy }
        let firstID = try #require(session.parSet?.id)

        // The folder is granted: the volumes beside the opened file can now be read.
        try addVolumes(to: folder)
        session.folderIsReadable = { _ in true }
        session.startVerify(using: engine, autoRepair: false)
        try await settle { session.parSet?.recoveryCountKnown == true }

        let set = try #require(session.parSet)
        #expect(set.recoveryCountKnown)
        #expect(set.recoveryBlocksAvailable == 7)
        #expect(set.sourceBlockCount == 15)
        #expect(set.id == firstID)
        #expect(set.parFiles.count == 4)
        #expect(
            session.log.contains("Read the set again with access to its folder: 7 recovery blocks.")
        )
    }

    @Test func aFolderStillOutOfReachKeepsTheCountUnknown() async throws {
        let folder = try folderWithoutVolumes()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = OperationSession()
        session.folderIsReadable = { _ in false }
        session.open(folder.appendingPathComponent("set.par2"))
        try await settle { !session.isBusy }

        session.startVerify(using: engine, autoRepair: false)
        try await settle { !session.isBusy }
        try await Task.sleep(for: .milliseconds(100))

        #expect(session.parSet?.recoveryCountKnown == false)
        #expect(!session.log.contains { $0.hasPrefix("Read the set again") })
    }

    @Test func aSetWithNoRecoveryBlocksSaysZero() async throws {
        let folder = try folderWithoutVolumes()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = OperationSession()
        session.open(folder.appendingPathComponent("set.par2"))
        try await settle { !session.isBusy }

        let set = try #require(session.parSet)
        #expect(set.recoveryCountKnown)
        #expect(set.recoveryBlocksAvailable == 0)
    }

    @Test func aSetReadWithItsFolderNeedsNoSecondRead() async throws {
        let session = OperationSession()
        session.open(Self.source.appendingPathComponent("set.par2"))
        try await settle { !session.isBusy }
        #expect(session.parSet?.recoveryCountKnown == true)
        #expect(session.parSet?.recoveryBlocksAvailable == 7)

        session.startVerify(using: engine, autoRepair: false)
        try await settle { !session.isBusy }
        try await Task.sleep(for: .milliseconds(50))
        #expect(!session.log.contains { $0.hasPrefix("Read the set again") })
    }
}
