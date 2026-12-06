import Foundation
import Testing

@testable import ModernPARCore
@testable import Par2Kit

/// Cancel during a create, pressed in the window as the engine reaches a given step: the set
/// the engine had finished writing when Cancel arrived is kept and the window says it was
/// created; a set it had not finished is removed and the window says Canceled.
@MainActor
struct LateCreateCancelTests {

    private func makeFolder() throws -> (dir: URL, files: [URL]) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("late-cancel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var files: [URL] = []
        for (name, size) in [("alpha.bin", 2 << 20), ("beta.bin", 1 << 20)] {
            let url = dir.appendingPathComponent(name)
            try Data((0..<size).map { _ in UInt8.random(in: .min ... .max) }).write(to: url)
            files.append(url)
        }
        return (dir, files)
    }

    /// Whether the press happened, or the engine stopped waiting for it. The engine holds the
    /// process's one engine operation while it waits, so a press that never comes must not
    /// keep it waiting for ever: that would stop every other test's engine work.
    private final class Press: @unchecked Sendable {
        enum State { case waiting, pressed, gaveUp }
        private let lock = NSLock()
        private var state = State.waiting

        /// waiting → pressed; false once the engine has given up.
        func claim() -> Bool { move(to: .pressed) }
        /// waiting → gaveUp; false if the press already happened.
        func giveUp() -> Bool { move(to: .gaveUp) }
        var gaveUp: Bool { lock.withLock { state == .gaveUp } }
        var isWaiting: Bool { lock.withLock { state == .waiting } }

        private func move(to next: State) -> Bool {
            lock.withLock {
                guard state == .waiting else { return false }
                state = next
                return true
            }
        }
    }

    /// Runs a create in `session`, pressing the session's Cancel when the engine prints
    /// `line`. The engine waits there until the press has been made, for at most two minutes
    /// (generous: CI runs every test in one starved process).
    private func create(
        in session: OperationSession, cancellingAt line: String
    ) async throws -> (dir: URL, parFile: URL) {
        let (dir, files) = try makeFolder()
        let parFile = dir.appendingPathComponent("late.par2")
        let press = Press()
        let engine = EmbeddedEngine(
            repairsAutomatically: true, threadLimit: EngineThreadLimit(threadCount: 0),
            shimCallObserver: nil,
            createLineObserver: { printed, _ in
                // The engine can print the line more than once (a progress pass, then the
                // writing itself). Only the first waits: by a later one the press was made, or
                // the engine stopped waiting for it.
                guard printed == line, press.isWaiting else { return }
                let pressed = DispatchSemaphore(value: 0)
                @Sendable func tryPress() {
                    MainActor.assumeIsolated {
                        guard !press.gaveUp else { return }
                        // The window's Cancel, once the window shows the create running.
                        guard session.docStatus == .creating else {
                            DispatchQueue.main.async { tryPress() }
                            return
                        }
                        guard press.claim() else { return }
                        session.cancel()
                        pressed.signal()
                    }
                }
                DispatchQueue.main.async { tryPress() }
                if pressed.wait(timeout: .now() + 120) == .timedOut, !press.giveUp() {
                    // Pressed just as the wait ran out: the signal is on its way.
                    pressed.wait()
                }
            })
        session.startCreate(
            CreateRequest(
                parFile: parFile, files: files,
                options: CreateOptions(redundancyPercent: 10),
                folderBookmark: try? ScopedAccess.bookmark(for: dir)),
            using: engine)
        // Longer than the engine's two-minute wait for the press, so a press that never came
        // is reported below rather than left running.
        for _ in 0..<6000 where session.isBusy { try await Task.sleep(for: .milliseconds(25)) }
        #expect(
            !press.gaveUp,
            "Cancel was never pressed while the engine waited at “\(line)”: the window did not show the create running within two minutes"
        )
        #expect(!session.isBusy)
        return (dir, parFile)
    }

    @Test func aCancelTooLateToStopTheCreateEndsAsCreated() async throws {
        let session = OperationSession()
        let run = try await create(in: session, cancellingAt: "Writing verification packets")
        defer { try? FileManager.default.removeItem(at: run.dir) }

        // The window says what is on disk: a complete set, created.
        #expect(session.docStatus == .createdSuccessfully)
        #expect(session.placedURL == run.parFile)
        #expect(session.log.contains("Done"))
        #expect(
            session.log.contains(
                "Too late to cancel: the PAR set was already written, so it was kept."))
        #expect(session.lastRunEnd?.kind == .create)
        #expect(session.lastRunEnd?.wasCancelled == false)
        #expect(session.lastRunEnd?.status == .createdSuccessfully)
        #expect(FileManager.default.fileExists(atPath: run.parFile.path))
        // And the run end gives the created-set notification, as any create does.
        var notices = CompletionNotices()
        let notice = notices.runEnded(
            session.lastRunEnd,
            context: CompletionNoticeContext(
                documentName: "late.par2", revealURL: run.parFile,
                revealFolder: run.dir, unattended: false))
        #expect(notice?.outcome == .created)
    }

    @Test func aCancelInTimeRemovesThePartialSet() async throws {
        let session = OperationSession()
        let run = try await create(in: session, cancellingAt: "Writing recovery packets")
        defer { try? FileManager.default.removeItem(at: run.dir) }

        #expect(session.docStatus == .cancelled)
        #expect(session.placedURL == nil)
        #expect(!session.log.contains { $0.hasPrefix("Too late to cancel") })
        #expect(session.lastRunEnd?.wasCancelled == true)
        let left = try FileManager.default.contentsOfDirectory(atPath: run.dir.path)
        #expect(left.sorted() == ["alpha.bin", "beta.bin"])
    }
}
