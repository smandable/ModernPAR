import Foundation
import Testing

@testable import ModernPARCore

/// Cancelling an extraction from the window drops its event stream, so the extractor's own
/// end-of-run row handling never arrives; the session settles the rows itself.
@MainActor
struct ExtractCancelRowsTests {

    /// Lists three files, extracts the first, fails the second, starts the third, then hangs
    /// until cancelled.
    struct HangingExtractor: ArchiveExtractor {
        let rows: [FileEntry]
        func extract(
            _ archive: SessionRoute, options: ExtractOptions, password: any PasswordProvider,
            conflicts: any ConflictResolver
        ) -> AsyncStream<EngineEvent> {
            let rows = rows
            return AsyncStream { continuation in
                continuation.yield(.filesDiscovered(rows))
                continuation.yield(.docStatusChanged(.extracting))
                continuation.yield(.fileStatusChanged(id: rows[0].id, status: .ok))
                continuation.yield(
                    .fileStatusChanged(id: rows[1].id, status: .unrecoverableCorrupt))
                continuation.yield(.fileStatusChanged(id: rows[2].id, status: .checking))
            }
        }
    }

    struct NoPassword: PasswordProvider {
        func password(forVolume name: String) async -> String? { nil }
    }

    struct KeepBoth: ConflictResolver {
        func resolve(conflictAt url: URL) async -> ConflictPolicy { .keepBoth }
    }

    @Test func cancellingAnExtractionLeavesNothingReadingExtracted() async throws {
        let rows = ["a.bin", "b.bin", "c.bin"].map { FileEntry(name: $0, sizeBytes: 1) }
        let session = OperationSession()
        session.startExtract(
            SessionRoute(mode: .extractArchive), using: HangingExtractor(rows: rows),
            password: NoPassword(), conflicts: KeepBoth())
        // Event-driven wait (a step cap, no wall-clock budget): until the third row is being
        // extracted.
        for _ in 0..<100_000 where session.rows.count < 3 || session.rows[2].status != .checking {
            await Task.yield()
        }
        try #require(session.rows.count == 3 && session.rows[2].status == .checking)
        session.cancel()
        #expect(session.docStatus == .cancelled)
        #expect(session.rows.map(\.status) == [.pending, .unrecoverableCorrupt, .pending])
        #expect(session.log.last == "Nothing was extracted.")
    }

    @Test func cancellingAVerifyLeavesItsRowsAlone() async throws {
        struct HangingVerify: PAR2Engine {
            let row: FileEntry
            func run(_ route: SessionRoute) -> AsyncStream<EngineEvent> {
                let row = row
                return AsyncStream { continuation in
                    continuation.yield(.filesDiscovered([row]))
                    continuation.yield(.docStatusChanged(.checking))
                    continuation.yield(.fileStatusChanged(id: row.id, status: .ok))
                }
            }
        }
        let row = FileEntry(name: "a.bin", sizeBytes: 1)
        let session = OperationSession()
        session.start(SessionRoute(mode: .verifyRepair), engine: HangingVerify(row: row))
        for _ in 0..<100_000 where session.rows.first?.status != .ok { await Task.yield() }
        try #require(session.rows.first?.status == .ok)
        session.cancel()
        #expect(session.rows.first?.status == .ok)
        #expect(!session.log.contains("Nothing was extracted."))
    }
}
