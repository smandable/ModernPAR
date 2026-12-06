import CUnrar
import Foundation
import ModernPARCore
import Testing

@testable import ArchiveKit

/// One RAR entry that cannot be written (here a name longer than a Mac file name may be) is
/// that entry's failure, not the run's: the entries around it are still delivered, the run
/// reads as failed, and the archive is kept.
struct RARPerFileFailureTests {

    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/rar")

    private func extract(
        _ archive: String, disposal: SegmentDisposal = .deletePermanently,
        password: String? = nil, keepBroken: Bool = false
    ) async throws -> (events: [EngineEvent], folder: URL) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("rar-per-file-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let anchor = folder.appendingPathComponent(archive)
        try FileManager.default.copyItem(
            at: Self.fixtures.appendingPathComponent(archive), to: anchor)
        let route = SessionRoute(
            mode: .extractArchive,
            folderBookmark: try? ScopedAccess.bookmark(for: folder),
            anchorBookmark: try ScopedAccess.bookmark(for: anchor))
        let stream = RARExtractor(trash: .unavailable, nameRules: { _ in .caseBlind }).extract(
            route, options: ExtractOptions(keepBrokenFiles: keepBroken, segmentDisposal: disposal),
            password: CountingPasswordProvider(password), conflicts: AutoConflictResolver(.cancel))
        var events: [EngineEvent] = []
        for await event in stream { events.append(event) }
        return (events, folder)
    }

    private func rowStatuses(_ events: [EngineEvent]) -> [(name: String, status: FileStatus)] {
        var rows: [FileEntry] = []
        var last: [UUID: FileStatus] = [:]
        for event in events {
            switch event {
            case .filesDiscovered(let found): rows += found
            case .fileStatusChanged(let id, let status): last[id] = status
            default: break
            }
        }
        return rows.map { ($0.name, last[$0.id] ?? $0.status) }
    }

    @Test func anEntryThatCannotBeCreatedFailsAloneAndTheRestIsDelivered() async throws {
        let (events, folder) = try await extract("long-name.rar")
        defer { try? FileManager.default.removeItem(at: folder) }

        guard case .finished(.failure(let error)) = events.last else {
            Issue.record("expected a failed run, got \(events.suffix(3))")
            return
        }
        guard case .engine(let code, _) = error else {
            Issue.record("expected an engine error, got \(error)")
            return
        }
        #expect(code == Int32(UNRARSHIM_CREATE_ERROR.rawValue))

        let out = folder.appendingPathComponent("long-name")
        #expect(
            FileManager.default.fileExists(atPath: out.appendingPathComponent("first.txt").path))
        #expect(FileManager.default.fileExists(atPath: out.appendingPathComponent("last.txt").path))
        #expect(
            rowStatuses(events).map(\.status) == [.ok, .unrecoverableCorrupt, .ok],
            "got \(rowStatuses(events))")
        // A failed run never disposes of the archive.
        #expect(
            FileManager.default.fileExists(
                atPath: folder.appendingPathComponent("long-name.rar").path))
        let lines = events.compactMap { if case .logLine(let line) = $0 { line } else { nil } }
        #expect(lines.contains { $0.hasPrefix("Could not create \"nnnn") })
    }

    /// A file that cannot be created under its planned name is not written anywhere else:
    /// UnRAR's retry under a "corrected" name (here `lock_ed` for `lock?ed`) would land on an
    /// earlier entry and replace it.
    /// (Root opens a folder with no permissions, so the file could be created.)
    @Test(.enabled(if: getuid() != 0, "permissions do not stop root"))
    func aFileThatCannotBeCreatedIsNotWrittenUnderAnotherName() async throws {
        let (events, folder) = try await extract("retry-name.rar")
        defer { try? FileManager.default.removeItem(at: folder) }
        guard case .finished(.failure(.engine(let code, _))) = events.last else {
            Issue.record("expected a failed run, got \(events.suffix(3))")
            return
        }
        #expect(code == Int32(UNRARSHIM_CREATE_ERROR.rawValue))
        let out = folder.appendingPathComponent("retry-name")
        #expect(
            try String(contentsOf: out.appendingPathComponent("lock_ed/f.txt"), encoding: .utf8)
                == "real\n")
        #expect(
            try FileManager.default.contentsOfDirectory(
                atPath: out.appendingPathComponent("lock_ed").path) == ["f.txt"])
        #expect(
            !FileManager.default.fileExists(
                atPath: out.appendingPathComponent("lock?ed/f.txt").path))
        #expect(
            rowStatuses(events).map(\.status) == [.ok, .unrecoverableCorrupt, .ok],
            "got \(rowStatuses(events))")
    }

    /// A file the disk refuses says nothing about the password: a wrong password on a RAR 3.x
    /// archive still reads as one (the user is asked again, nothing is placed, not even the
    /// garbage "keep broken files" would keep), and the right one delivers everything else.
    @Test func aRefusedFileDoesNotHideAWrongPassword() async throws {
        let (events, folder) = try await extract(
            "rar3-partly-encrypted-long-name.rar", password: "wrong", keepBroken: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        guard case .finished(.failure(.badPassword)) = events.last else {
            Issue.record("expected a wrong password, got \(events.suffix(3))")
            return
        }
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: folder.path)
                == ["rar3-partly-encrypted-long-name.rar"])

        let (good, goodFolder) = try await extract(
            "rar3-partly-encrypted-long-name.rar", password: "12345678")
        defer { try? FileManager.default.removeItem(at: goodFolder) }
        guard case .finished(.failure(.engine(let code, _))) = good.last else {
            Issue.record("expected a failed run, got \(good.suffix(3))")
            return
        }
        #expect(code == Int32(UNRARSHIM_CREATE_ERROR.rawValue))
        #expect(
            rowStatuses(good).map(\.status) == [.ok, .ok, .unrecoverableCorrupt],
            "got \(rowStatuses(good))")
        let out = goodFolder.appendingPathComponent("rar3-partly-encrypted-long-name")
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: out.path).sorted()
                == ["bar.txt", "foo.txt"])
    }

    /// UnRAR's library hands over at most 1,023 characters of a name: a longer one arrives cut
    /// short, its real place unknown. Such entries are withheld (nothing written, not even
    /// their folders), never written under the cut name, and the rest is delivered.
    @Test func aNameTooLongToReadWholeIsWithheld() async throws {
        let (events, folder) = try await extract("deep-name.rar")
        defer { try? FileManager.default.removeItem(at: folder) }
        guard case .finished(.success(let summary)) = events.last else {
            Issue.record("expected a partial run, got \(events.suffix(3))")
            return
        }
        #expect(!summary.payloadFullyDelivered)
        #expect(
            rowStatuses(events).map(\.status) == [.ok, .notInSet, .notInSet, .ok],
            "got \(rowStatuses(events))")
        let out = folder.appendingPathComponent("deep-name")
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: out.path).sorted()
                == ["first.txt", "last.txt"])
        let lines = events.compactMap { if case .logLine(let line) = $0 { line } else { nil } }
        #expect(
            lines.filter { $0.hasSuffix("(its name is too long to be read whole).") }.count == 2)
        #expect(!lines.contains { $0.hasPrefix("Saved ") })
        #expect(
            FileManager.default.fileExists(
                atPath: folder.appendingPathComponent("deep-name.rar").path))
    }

    /// A planned place that does not fit the engine's buffer withholds the entry: it is never
    /// left to the engine's own path.
    @Test func aPlaceThatDoesNotFitWithholdsTheEntry() {
        let (stream, continuation) = AsyncStream<EngineEvent>.makeStream()
        let token = ExtractCancelToken()
        let bridge = ExtractBridge(
            continuation: continuation, idsByName: [:], legacyEncryptedNames: [],
            totalBytes: 0,
            broker: PasswordBroker(
                provider: CountingPasswordProvider(nil), token: token, archiveName: "a"),
            token: token, overridePathsByIndex: [0: "/staging/a.txt", 1: "/staging/b.txt"])
        var buffer = [CChar](repeating: 0, count: 16)
        buffer.withUnsafeMutableBufferPointer { buf in
            #expect(
                RARExtractor.destination(
                    forEntry: 0, bridge: bridge, buffer: buf.baseAddress, size: 16) == 1)
            #expect(String(cString: buf.baseAddress!) == "/staging/a.txt")
            #expect(
                RARExtractor.destination(
                    forEntry: 1, bridge: bridge, buffer: buf.baseAddress, size: 8) == -1)
            #expect(
                RARExtractor.destination(
                    forEntry: 2, bridge: bridge, buffer: buf.baseAddress, size: 16) == -1)
        }
        bridge.fileDone("b.txt", code: Int32(UNRARSHIM_WITHHELD.rawValue), index: 1)
        continuation.finish()
        #expect(bridge.skipped == 1)
        _ = stream
    }

    // MARK: - Runs that stop part-way

    /// Like zip and 7z, a RAR that stops being readable part-way keeps the files finished
    /// before that point: the cut-off file fails its checksum and is not delivered, and the
    /// run reads as failed. (A missing later volume stops the run before anything is
    /// extracted, as a 7z split missing a piece does: the listing has to read every volume.)
    @Test func aTruncatedArchiveKeepsTheFilesFinishedBeforeTheCut() async throws {
        let (events, folder) = try await extract("truncated.rar")
        defer { try? FileManager.default.removeItem(at: folder) }
        guard case .finished(.failure(.engine(let code, _))) = events.last else {
            Issue.record("expected a failed run, got \(events.suffix(3))")
            return
        }
        #expect(code == Int32(UNRARSHIM_BAD_DATA.rawValue))
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        #expect(Set(names) == ["truncated.rar", "stest1.txt"], "got \(names)")
        #expect(rowStatuses(events).map(\.status) == [.ok, .unrecoverableCorrupt])
    }

    /// The "extracted N of M" count is of files: folder entries are not counted.
    @Test func theExtractedCountCountsFilesOnly() async throws {
        let (events, folder) = try await extract("corrupt-middle.rar")
        defer { try? FileManager.default.removeItem(at: folder) }
        let lines = events.compactMap { if case .logLine(let line) = $0 { line } else { nil } }
        #expect(lines.contains("Extracted 3 of 4 file(s); 1 failed."), "got \(lines)")
    }
}
