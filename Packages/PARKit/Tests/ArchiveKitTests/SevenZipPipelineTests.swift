import ArchiveKit
import Foundation
import ModernPARCore
import Observation
import Par2Kit
import Testing

/// The post-processing chain for 7z with the real engines and no UI: a PAR2 set over a 7z
/// (single file, or every volume of a split) → open → verify passes → the standard rules pick
/// the 7z rule → the app model hands over the 7z extractor → the files land beside the set.
/// Waits go through observation, never a clock.
@MainActor
struct SevenZipPipelineTests {

    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/7z")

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

    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async {
        while !condition() {
            await withCheckedContinuation { continuation in
                let once = Once(continuation)
                let met = withObservationTracking {
                    condition()
                } onChange: {
                    once.resume()
                }
                if met { once.resume() }
            }
        }
    }

    struct NoPassword: PasswordProvider {
        func password(forVolume name: String) async -> String? { nil }
    }

    struct CancelConflicts: ConflictResolver {
        func resolve(conflictAt url: URL) async -> ConflictPolicy { .cancel }
    }

    private func runPipeline(payload names: [String]) async throws -> (
        session: OperationSession, folder: URL, ruleName: String
    ) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("7z-pipeline-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let payload = names.map { folder.appendingPathComponent($0) }
        for (name, url) in zip(names, payload) {
            try FileManager.default.copyItem(
                at: Self.fixtures.appendingPathComponent(name), to: url)
        }
        let parFile = folder.appendingPathComponent("set.par2")
        try await Par2Create.createSet(
            parFile: parFile, files: payload, blockSize: 4096, recoveryBlockCount: 8)

        let session = OperationSession()
        session.open(parFile, thenVerifyUsing: EmbeddedEngine(), autoRepair: true)
        await waitUntil { session.postProcessReady > 0 && !session.isBusy }
        #expect(session.docStatus.isGreenEndState, "got \(session.docStatus)")

        // The decision PostProcessor makes in the UI, with the app model's routing.
        let model = AppModel(
            par2Engine: MockEngine(), archiveExtractor: RARExtractor(),
            zipExtractor: ZipExtractor(), sevenZipExtractor: SevenZipExtractor())
        let match = try #require(PostProcessRules.standard.firstMatch(inRows: session.rows))
        #expect(match.rule.action == .builtIn7z)
        let extractor = try #require(model.extractor(for: match.rule.action))
        let endedBefore = session.runEnded
        session.chainIntoArchive(
            folder.appendingPathComponent(match.file.nameOnDisk), ruleName: match.rule.name,
            using: extractor, password: NoPassword(), conflicts: CancelConflicts())
        await waitUntil { session.runEnded > endedBefore && !session.isBusy }
        return (session, folder, match.rule.name)
    }

    @Test func verifiedSevenZipChainsIntoExtraction() async throws {
        let (session, folder, ruleName) = try await runPipeline(payload: ["lzma2.7z"])
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(ruleName == "Built-in 7-Zip")
        #expect(session.docStatus == .extractedSuccessfully, "got \(session.docStatus)")
        let out = folder.appendingPathComponent("lzma2")
        #expect(session.placedURL?.lastPathComponent == "lzma2")
        #expect(
            FileManager.default.fileExists(
                atPath: out.appendingPathComponent("sub/deeper/text.txt").path))
        #expect(session.log.contains { $0.contains("Post-processing (Built-in 7-Zip)") })
    }

    @Test func verifiedSplitSevenZipChainsFromItsFirstVolume() async throws {
        let (session, folder, ruleName) = try await runPipeline(
            payload: ["split.7z.001", "split.7z.002", "split.7z.003"])
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(ruleName == "Built-in 7-Zip (split)")
        #expect(session.docStatus == .extractedSuccessfully, "got \(session.docStatus)")
        let out = folder.appendingPathComponent("split")
        #expect(
            FileManager.default.fileExists(atPath: out.appendingPathComponent("sub/rand.bin").path))
        #expect(session.log.contains { $0.contains("in 3 volumes") })
    }
}
