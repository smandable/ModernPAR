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

    /// A recovery file the parser stopped reading early (it opens with far more damaged
    /// packet headers than damage would leave): the open says so, by name.
    @Test func aPar2FileReadOnlyInPartIsNamedAtOpen() async throws {
        let source = OpenSessionTests.fixtures.appendingPathComponent("par2cmdline")
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("stopped-early-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.copyItem(at: source, to: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let index = folder.appendingPathComponent("set.par2")
        try Self.prefixedWithFailingHeaders(try Data(contentsOf: index), bytes: 128 * 1024)
            .write(to: index)

        let session = OperationSession()
        session.open(index)
        await session.task?.value
        #expect(session.parSet != nil, "the other files of the set still describe it")
        #expect(
            session.log.contains(
                "Stopped reading \"set.par2\" early: it holds more damaged packet headers than a damaged file would, so packets after that point were not used."
            ))
    }

    /// `bytes` of packet headers, one every 16 bytes, each claiming the rest of the file, in
    /// front of `data`.
    static func prefixedWithFailingHeaders(_ data: Data, bytes: Int) -> Data {
        let total = bytes + data.count
        var out = Data(capacity: total)
        var offset = 0
        while offset < bytes {
            out.append(Par2Parser.packetMagic)
            var length = UInt64(total - offset).littleEndian
            withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
            offset += 16
        }
        out.append(data)
        return out
    }
}
