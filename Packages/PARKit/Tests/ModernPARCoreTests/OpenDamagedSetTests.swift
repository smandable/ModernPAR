import Foundation
import Testing

@testable import ModernPARCore

/// Opening a set whose files are damaged in ways the engine works around: the window opens
/// it the same way, shows its files, says what it worked around, and verifies.
@MainActor
struct OpenDamagedSetTests {
    typealias RecordingEngine = VerifyOnlyTests.RecordingEngine

    /// A PAR1 index whose file list cannot be read, with an intact volume beside it: the
    /// list comes from the volume, the log says so, and the open verifies.
    @Test func aPar1SetWithAnUnreadableIndexListOpensFromAVolume() async throws {
        let hardening = Par1HardeningTests()
        let folder = try hardening.stage("five-files")
        defer { try? FileManager.default.removeItem(at: folder) }
        try hardening.breakTheFileList(in: folder)

        let anchor = folder.appendingPathComponent("fivefiles.par")
        let session = OperationSession()
        session.open(anchor)
        await session.task?.value
        #expect(session.docStatus == .waitingToStart)
        #expect(session.rows.map(\.name).contains("one.dat"))
        #expect(session.log.contains { $0.contains("read from fivefiles.p01 instead") })
        #expect(!session.log.contains { $0.contains("control hash") })

        // A fresh open verifies it (the verify's own run then replaces the rows and log).
        let engine = RecordingEngine()
        let verifying = OperationSession()
        defer { verifying.cancel() }
        verifying.open(anchor, thenVerifyUsing: engine)
        await verifying.task?.value
        #expect(engine.routes.count == 1, "the open verifies")
    }
}
