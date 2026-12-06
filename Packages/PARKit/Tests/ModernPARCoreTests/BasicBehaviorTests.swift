import Foundation
import Testing

@testable import ModernPARCore

/// The Basic-tab behaviors (doc-01 §5.1): `AutoDeletePnn` moves the set's par files to the
/// Trash (ROADMAP Phase 7). When it fires is covered by `ParFileCleanupTests`.
@MainActor
struct BasicBehaviorTests {
    /// Sweeps go here, never into the real Trash.
    private let trash = ScratchTrash()


    static let fixtures = Bundle.module.url(forResource: "Fixtures", withExtension: nil)!

    private func waitUntilIdle(_ session: OperationSession) async throws {
        for _ in 0..<200 where session.isBusy {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(!session.isBusy, "session never finished parsing")
    }

    /// Copies the golden par2cmdline fixture set into a scratch folder (trashing must never
    /// touch the real fixtures).
    private func stageFixtureSet() throws -> URL {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("autodelete-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.copyItem(
            at: Self.fixtures.appendingPathComponent("par2cmdline"), to: scratch)
        return scratch
    }

    @Test func parsedSetRecordsItsContributingParFiles() async throws {
        let session = OperationSession(trashItem: trash.move)
        session.open(Self.fixtures.appendingPathComponent("par2cmdline/set.par2"))
        try await waitUntilIdle(session)
        let parFiles = try #require(session.parSet?.parFiles)
        #expect(!parFiles.isEmpty)
        #expect(parFiles.allSatisfy { $0.pathExtension.lowercased() == "par2" })
        #expect(parFiles.contains { $0.lastPathComponent == "set.par2" })
    }

    @Test func trashParFilesMovesEveryContributingParFileAndLogsIt() async throws {
        let folder = try stageFixtureSet()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = OperationSession(trashItem: trash.move)
        session.open(folder.appendingPathComponent("set.par2"))
        try await waitUntilIdle(session)
        let parFiles = try #require(session.parSet?.parFiles)
        #expect(!parFiles.isEmpty)

        session.trashParFiles()

        for url in parFiles {
            #expect(
                !FileManager.default.fileExists(atPath: url.path),
                "\(url.lastPathComponent) should be in the Trash")
        }
        // The data files stay untouched — only par files are swept.
        let remaining = try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil)
        #expect(!remaining.isEmpty)
        #expect(remaining.allSatisfy { $0.pathExtension.lowercased() != "par2" })
        #expect(session.log.contains { $0.contains("to the Trash") })
        // Through the session's trash call: the files are in the stand-in Trash.
        #expect(trash.names == parFiles.map(\.lastPathComponent).sorted())
    }

    @Test func trashParFilesWithoutADocumentIsANoOp() {
        let session = OperationSession(trashItem: trash.move)
        session.trashParFiles()
        #expect(session.log.isEmpty)
    }

    @Test func trashParFilesIsIdempotent() async throws {
        let folder = try stageFixtureSet()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = OperationSession(trashItem: trash.move)
        session.open(folder.appendingPathComponent("set.par2"))
        try await waitUntilIdle(session)

        session.trashParFiles()
        let linesAfterFirst = session.log.count
        // The pars are already gone — the second sweep must not log or fail.
        session.trashParFiles()
        #expect(session.log.count == linesAfterFirst)
    }

    @Test func failureEndStatesAreExactlyTheNotifiableOnes() {
        #expect(DocStatus.notValid.isFailureEndState)
        #expect(DocStatus.internalError.isFailureEndState)
        #expect(DocStatus.extractionFailed.isFailureEndState)
        #expect(DocStatus.createFailed.isFailureEndState)
        #expect(DocStatus.needMoreRecovery(blocks: 3).isFailureEndState)
        // Consent and in-flight states never notify.
        #expect(!DocStatus.repairNeeded.isFailureEndState)
        #expect(!DocStatus.checking.isFailureEndState)
        #expect(!DocStatus.allFilesOK.isFailureEndState)
        #expect(!DocStatus.waitingToStart.isFailureEndState)
        // No state is both green and a failure.
        #expect(!DocStatus.restoredSuccessfully.isFailureEndState)
    }
}
