import Foundation
import Testing

@testable import ModernPARCore

/// When `AutoDeletePnn` ("Move PAR files to the Trash after a successful repair or
/// extraction") sweeps a set's par files: after a restore, or after an extraction run from the
/// set's window succeeds — never after a clean verify alone, a failed/cancelled/declined
/// extraction, or an archive opened on its own; at most once per document; and always the
/// whole set, including volumes the sandboxed parse could not see. (doc-01 §5.1; GitHub
/// issue #3)
@MainActor
struct ParFileCleanupTests {
    /// Sweeps go here, never into the real Trash.
    private let trash = ScratchTrash()


    static let fixtures = Bundle.module.url(forResource: "Fixtures", withExtension: nil)!

    /// The PAR2 fixture's par files: an index and three recovery volumes.
    static let par2Names = [
        "set.par2", "set.vol0+1.par2", "set.vol1+2.par2", "set.vol3+4.par2",
    ]

    // MARK: Fakes

    final class ScriptedEngine: PAR2Engine, @unchecked Sendable {
        let events: [EngineEvent]
        init(events: [EngineEvent]) { self.events = events }
        func run(_ route: SessionRoute) -> AsyncStream<EngineEvent> {
            AsyncStream { continuation in
                for event in events { continuation.yield(event) }
                continuation.finish()
            }
        }
    }

    struct FakeExtractor: ArchiveExtractor {
        let events: [EngineEvent]
        func extract(
            _ archive: SessionRoute, options: ExtractOptions,
            password: any PasswordProvider, conflicts: any ConflictResolver
        ) -> AsyncStream<EngineEvent> {
            AsyncStream { continuation in
                for event in events { continuation.yield(event) }
                continuation.finish()
            }
        }
    }

    struct NoPassword: PasswordProvider {
        func password(forVolume name: String) async -> String? { nil }
    }

    struct KeepBoth: ConflictResolver {
        func resolve(conflictAt url: URL) async -> ConflictPolicy { .keepBoth }
    }

    static let extractedOK: [EngineEvent] = [
        .docStatusChanged(.extracting),
        .docStatusChanged(.extractedSuccessfully),
        .finished(.success(OperationSummary(payloadFullyDelivered: true))),
    ]

    /// What the extractors report when entries were skipped (unsafe links) or nothing was
    /// placed: a green run that did NOT deliver the whole payload — its volumes are kept.
    static let extractedPartially: [EngineEvent] = [
        .docStatusChanged(.extracting),
        .docStatusChanged(.extractedSuccessfully),
        .finished(.success(OperationSummary(payloadFullyDelivered: false))),
    ]

    // MARK: Helpers

    private func waitUntilIdle(_ session: OperationSession) async throws {
        for _ in 0..<400 where session.isBusy {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!session.isBusy, "session never went idle")
    }

    /// A scratch copy of the PAR2 fixture plus a stand-in archive payload — trashing must
    /// never touch the real fixtures.
    private func stagePar2Set() throws -> URL {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("parcleanup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.copyItem(
            at: Self.fixtures.appendingPathComponent("par2cmdline"), to: scratch)
        try Data("not really a rar".utf8).write(to: scratch.appendingPathComponent("payload.rar"))
        return scratch
    }

    private func exists(_ folder: URL, _ name: String) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path)
    }

    private func sweepLines(_ session: OperationSession) -> Int {
        session.log.filter { $0.contains("to the Trash") }.count
    }

    /// Opens the set and runs a scripted verify/repair ending in `endState`.
    private func openAndVerify(
        _ anchor: URL, endState: DocStatus, autoTrash: Bool = true
    ) async throws -> OperationSession {
        let session = OperationSession(trashItem: trash.move)
        session.trashesParFilesWhenDone = autoTrash
        session.open(
            anchor,
            thenVerifyUsing: ScriptedEngine(events: [
                .docStatusChanged(endState),
                .finished(.success(OperationSummary())),
            ]),
            autoRepair: true)
        for _ in 0..<400 where session.docStatus != endState || session.isBusy {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(session.docStatus == endState)
        return session
    }

    /// What the post-process chain (and Operation ▸ Apply Rule) does after a green verify.
    private func chainExtraction(
        _ session: OperationSession, folder: URL, events: [EngineEvent]
    ) async throws {
        session.chainIntoArchive(
            folder.appendingPathComponent("payload.rar"), ruleName: "Built-in Unrar",
            using: FakeExtractor(events: events), password: NoPassword(), conflicts: KeepBoth())
        try await waitUntilIdle(session)
    }

    // MARK: Verify / repair

    @Test func cleanVerifyAloneKeepsTheParFiles() async throws {
        // Someone keeping a set for safekeeping verifies it now and then; that must never
        // cost them the recovery data.
        let folder = try stagePar2Set()
        defer { try? FileManager.default.removeItem(at: folder) }
        for endState in [DocStatus.allFilesOK, .allFilesOKWithRenames] {
            let session = try await openAndVerify(
                folder.appendingPathComponent("set.par2"), endState: endState)
            #expect(!session.parFilesAreDone)
            #expect(Self.par2Names.allSatisfy { exists(folder, $0) })
            #expect(sweepLines(session) == 0)
        }
    }

    @Test func restoreSweepsTheWholeSetAndLeavesTheDataFiles() async throws {
        for endState in [DocStatus.restoredSuccessfully, .restoredWithRenames] {
            let folder = try stagePar2Set()
            defer { try? FileManager.default.removeItem(at: folder) }
            let session = try await openAndVerify(
                folder.appendingPathComponent("set.par2"), endState: endState)
            #expect(Self.par2Names.allSatisfy { !exists(folder, $0) }, "\(endState)")
            #expect(exists(folder, "file-a.bin") && exists(folder, "tiny.bin"))
            #expect(exists(folder, "payload.rar"))
            #expect(session.parFilesSwept)
            #expect(session.log.contains("Moved 4 par files to the Trash."))
        }
    }

    @Test func nothingIsSweptWithThePreferenceOff() async throws {
        let folder = try stagePar2Set()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try await openAndVerify(
            folder.appendingPathComponent("set.par2"), endState: .restoredSuccessfully,
            autoTrash: false)
        try await chainExtraction(session, folder: folder, events: Self.extractedOK)
        #expect(session.docStatus == .extractedSuccessfully)
        #expect(Self.par2Names.allSatisfy { exists(folder, $0) })
        #expect(!session.parFilesSwept)
    }

    @Test func failedRepairKeepsTheParFiles() async throws {
        let folder = try stagePar2Set()
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try await openAndVerify(
            folder.appendingPathComponent("set.par2"), endState: .needMoreRecovery(blocks: 3))
        #expect(Self.par2Names.allSatisfy { exists(folder, $0) })
    }

    // MARK: Extraction from the set's window

    @Test func cleanVerifyThenSuccessfulExtractionSweepsTheSet() async throws {
        // The issue #3 case: the set checks out, the payload extracts, the pars go.
        let folder = try stagePar2Set()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try await openAndVerify(
            folder.appendingPathComponent("set.par2"), endState: .allFilesOK)
        #expect(Self.par2Names.allSatisfy { exists(folder, $0) })

        try await chainExtraction(session, folder: folder, events: Self.extractedOK)

        #expect(session.docStatus == .extractedSuccessfully)
        #expect(Self.par2Names.allSatisfy { !exists(folder, $0) })
        #expect(exists(folder, "file-a.bin") && exists(folder, "payload.rar"))
        #expect(session.log.contains("Moved 4 par files to the Trash."))
    }

    @Test func extractionThatDoesNotSucceedKeepsTheParFiles() async throws {
        let outcomes: [(String, [EngineEvent])] = [
            (
                "engine failure",
                [
                    .docStatusChanged(.extracting),
                    .finished(.failure(.engine(code: 3, message: "CRC error"))),
                ]
            ),
            (
                "password declined",
                [.docStatusChanged(.extracting), .finished(.failure(.passwordNeeded))]
            ),
            (
                "wrong password",
                [.docStatusChanged(.extracting), .finished(.failure(.badPassword))]
            ),
            (
                "missing volume",
                [
                    .docStatusChanged(.extracting),
                    .finished(.failure(.volumeMissing("payload.r01"))),
                ]
            ),
            ("cancelled", [.docStatusChanged(.extracting), .finished(.failure(.cancelled))]),
        ]
        for (label, events) in outcomes {
            let folder = try stagePar2Set()
            defer { try? FileManager.default.removeItem(at: folder) }
            let session = try await openAndVerify(
                folder.appendingPathComponent("set.par2"), endState: .allFilesOK)
            try await chainExtraction(session, folder: folder, events: events)
            #expect(session.docStatus != .extractedSuccessfully, "\(label)")
            #expect(Self.par2Names.allSatisfy { exists(folder, $0) }, "\(label)")
            #expect(!session.parFilesSwept, "\(label)")
        }
    }

    @Test func aRetryThatSucceedsAfterAFailureSweeps() async throws {
        // Wrong password, then the right one: the Extract re-run is still this set's window.
        let folder = try stagePar2Set()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try await openAndVerify(
            folder.appendingPathComponent("set.par2"), endState: .allFilesOK)
        try await chainExtraction(
            session, folder: folder,
            events: [.docStatusChanged(.extracting), .finished(.failure(.badPassword))])
        #expect(Self.par2Names.allSatisfy { exists(folder, $0) })

        session.requestExtract(
            using: FakeExtractor(events: Self.extractedOK), password: NoPassword(),
            conflicts: KeepBoth(), preservingHistory: true)
        try await waitUntilIdle(session)
        #expect(Self.par2Names.allSatisfy { !exists(folder, $0) })
    }

    @Test func restoreThenExtractionSweepsOnlyOnce() async throws {
        let folder = try stagePar2Set()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try await openAndVerify(
            folder.appendingPathComponent("set.par2"), endState: .restoredSuccessfully)
        #expect(sweepLines(session) == 1)

        // A par file reappearing (say, restored from the Trash by hand) between the two runs
        // must not be swept again by the extraction: one sweep per document.
        try Data("PAR2\0PKT".utf8).write(to: folder.appendingPathComponent("set.par2"))
        try await chainExtraction(session, folder: folder, events: Self.extractedOK)

        #expect(session.docStatus == .extractedSuccessfully)
        #expect(sweepLines(session) == 1)
        #expect(exists(folder, "set.par2"))
    }

    @Test func anArchiveOpenedOnItsOwnNeverTouchesParFilesBesideIt() async throws {
        // A window that never held the set has no claim on its par files.
        let folder = try stagePar2Set()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = OperationSession(trashItem: trash.move)
        session.trashesParFilesWhenDone = true
        session.stageArchive(folder.appendingPathComponent("payload.rar"))
        session.requestExtract(
            using: FakeExtractor(events: Self.extractedOK), password: NoPassword(),
            conflicts: KeepBoth())
        try await waitUntilIdle(session)

        #expect(session.docStatus == .extractedSuccessfully)
        #expect(!session.parFilesAreDone)
        #expect(Self.par2Names.allSatisfy { exists(folder, $0) })
    }

    @Test func openingAnotherSetResetsTheOncePerDocumentGuard() async throws {
        let first = try stagePar2Set()
        let second = try stagePar2Set()
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let session = try await openAndVerify(
            first.appendingPathComponent("set.par2"), endState: .restoredSuccessfully)
        #expect(session.parFilesSwept)

        session.open(
            second.appendingPathComponent("set.par2"),
            thenVerifyUsing: ScriptedEngine(events: [
                .docStatusChanged(.restoredSuccessfully),
                .finished(.success(OperationSummary())),
            ]))
        try await Task.sleep(for: .milliseconds(20))
        try await waitUntilIdle(session)
        #expect(Self.par2Names.allSatisfy { !exists(second, $0) })
    }

    // MARK: Finding the whole set on disk

    @Test func sweepFindsVolumesTheParserNeverRead() throws {
        // A sandboxed open often parses with no folder access, so the set knows only its
        // anchor; the sweep must still take every volume of the same set.
        let folder = try stagePar2Set()
        defer { try? FileManager.default.removeItem(at: folder) }
        let full = try Par2Parser.loadSet(anchor: folder.appendingPathComponent("set.par2"))
        #expect(full.setIDVerified)
        let anchorOnly = ParSet(
            kind: .par2, parFiles: [folder.appendingPathComponent("set.par2")],
            setIdentifier: full.setID, setIdentifierVerified: true, baseName: "set")

        let found = ParSetMembers.files(of: anchorOnly).map(\.lastPathComponent)
        #expect(Set(found) == Set(Self.par2Names))
    }

    @Test func sweepNeverTakesAnotherSetOrAStrayFile() throws {
        let folder = try stagePar2Set()
        defer { try? FileManager.default.removeItem(at: folder) }
        let full = try Par2Parser.loadSet(anchor: folder.appendingPathComponent("set.par2"))
        // A .par2 of a different set (same magic, other Recovery Set ID), a truncated one,
        // and a non-PAR file wearing the extension.
        var foreign = Data("PAR2\0PKT".utf8)
        foreign.append(Data(count: 24))
        foreign.append(Data(repeating: 0xAB, count: 16))
        foreign.append(Data(count: 16))
        try foreign.write(to: folder.appendingPathComponent("other.par2"))
        try Data("PAR2".utf8).write(to: folder.appendingPathComponent("short.par2"))
        try Data(repeating: 0x41, count: 128).write(
            to: folder.appendingPathComponent("notes.par2"))
        // A same-set header on a non-PAR name is not a par file either.
        try FileManager.default.copyItem(
            at: folder.appendingPathComponent("set.vol0+1.par2"),
            to: folder.appendingPathComponent("set.vol0+1.bak"))

        let set = ParSet(par2: full, anchor: folder.appendingPathComponent("set.par2"))
        let found = Set(ParSetMembers.files(of: set).map(\.lastPathComponent))
        #expect(found == Set(Self.par2Names))
    }

    @Test func par1SetsSweepTheIndexAndEveryVolume() async throws {
        // PAR1 used to record no par files at all, so the preference silently did nothing.
        let source = Self.fixtures.appendingPathComponent("par1")
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("parcleanup1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["archive.par", "archive.p01", "archive.p02", "alpha.dat", "beta.dat"] {
            try FileManager.default.copyItem(
                at: source.appendingPathComponent(name), to: folder.appendingPathComponent(name))
        }
        let session = try await openAndVerify(
            folder.appendingPathComponent("archive.par"), endState: .allFilesOK)
        #expect(session.parSet?.kind == .par1)
        #expect(session.parSet?.setIdentifier != nil)
        let members = try #require(session.parSet.map(ParSetMembers.files(of:)))
        #expect(
            Set(members.map(\.lastPathComponent))
                == ["archive.par", "archive.p01", "archive.p02"])

        try Data("rar".utf8).write(to: folder.appendingPathComponent("payload.rar"))
        try await chainExtraction(session, folder: folder, events: Self.extractedOK)
        for name in ["archive.par", "archive.p01", "archive.p02"] {
            #expect(!exists(folder, name), "\(name)")
        }
        #expect(exists(folder, "alpha.dat") && exists(folder, "beta.dat"))
    }

    @Test func par1FileNamesAreRecognized() {
        for name in ["a.par", "a.PAR", "a.p01", "a.P99", "a.q00"] {
            #expect(ParSetMembers.isPar1FileName(URL(fileURLWithPath: "/x/\(name)")), "\(name)")
        }
        for name in ["a.par2", "a.p1", "a.pdf", "a.r00", "a.p001"] {
            #expect(!ParSetMembers.isPar1FileName(URL(fileURLWithPath: "/x/\(name)")), "\(name)")
        }
    }

    // MARK: Review fixes (GitHub issue #3 review)

    @Test func partialExtractionKeepsTheParFiles() async throws {
        // Skipped entries leave the archive volumes in place so the rest can be extracted
        // elsewhere; the PAR set protecting those volumes must stay too.
        let folder = try stagePar2Set()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = try await openAndVerify(
            folder.appendingPathComponent("set.par2"), endState: .allFilesOK)
        try await chainExtraction(session, folder: folder, events: Self.extractedPartially)

        #expect(session.docStatus == .extractedSuccessfully)
        #expect(!session.lastExtractionFullyDelivered)
        #expect(!session.parFilesAreDone)
        #expect(Self.par2Names.allSatisfy { exists(folder, $0) })
        #expect(!session.parFilesSwept)
    }

    @Test func extractionAfterAVerifyThatDidNotEndGreenKeepsTheParFiles() async throws {
        // Apply Rule works on any idle set window whose files match a rule — including one
        // whose set still needs its recovery data (a.zip fine, b.mkv damaged).
        for endState in [
            DocStatus.needMoreRecovery(blocks: 3), .repairNeeded, .needMoreFiles(count: 1),
            .cannotRestore, .internalError,
        ] {
            let folder = try stagePar2Set()
            defer { try? FileManager.default.removeItem(at: folder) }
            let session = try await openAndVerify(
                folder.appendingPathComponent("set.par2"), endState: endState)
            #expect(!session.lastVerifyEndedGreen, "\(endState)")
            try await chainExtraction(session, folder: folder, events: Self.extractedOK)

            #expect(session.docStatus == .extractedSuccessfully, "\(endState)")
            #expect(Self.par2Names.allSatisfy { exists(folder, $0) }, "\(endState)")
        }
    }

    @Test func extractionAfterACancelledVerifyKeepsTheParFiles() async throws {
        let folder = try stagePar2Set()
        defer { try? FileManager.default.removeItem(at: folder) }
        // A green verify first, then a re-verify the user cancels: the LAST verify counts.
        let session = try await openAndVerify(
            folder.appendingPathComponent("set.par2"), endState: .allFilesOK)
        #expect(session.lastVerifyEndedGreen)
        session.start(
            SessionRoute(mode: .verifyRepair),
            engine: ScriptedEngine(events: [
                .docStatusChanged(.checking), .finished(.failure(.cancelled)),
            ]))
        try await waitUntilIdle(session)
        #expect(!session.lastVerifyEndedGreen)

        try await chainExtraction(session, folder: folder, events: Self.extractedOK)
        #expect(session.docStatus == .extractedSuccessfully)
        #expect(Self.par2Names.allSatisfy { exists(folder, $0) })
    }

    @Test func extractionFromANeverVerifiedWindowKeepsTheParFiles() async throws {
        let folder = try stagePar2Set()
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = OperationSession(trashItem: trash.move)
        session.trashesParFilesWhenDone = true
        session.open(folder.appendingPathComponent("set.par2"))  // parse only, no verify
        try await waitUntilIdle(session)
        #expect(session.parSet != nil)

        try await chainExtraction(session, folder: folder, events: Self.extractedOK)
        #expect(session.docStatus == .extractedSuccessfully)
        #expect(Self.par2Names.allSatisfy { exists(folder, $0) })
    }

    @Test func extractionFromASetWithUnreliableChecksumsKeepsTheParFiles() async throws {
        // A set written with the empty-file checksum defect opens read-only and never
        // verifies; its par files are the user's only route to making it again.
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("parcleanup-shift-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.copyItem(
            at: Self.fixtures.appendingPathComponent("par2-empty-shift/affected"), to: folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("rar".utf8).write(to: folder.appendingPathComponent("payload.rar"))
        let names = ["data.par2", "data.vol0+2.par2", "data.vol2+1.par2", "data.vol3+1.par2"]

        let session = OperationSession(trashItem: trash.move)
        session.trashesParFilesWhenDone = true
        session.open(
            folder.appendingPathComponent("data.par2"),
            thenVerifyUsing: ScriptedEngine(events: Self.extractedOK), autoRepair: true)
        try await waitUntilIdle(session)
        #expect(session.docStatus == .unreliableChecksums)

        try await chainExtraction(session, folder: folder, events: Self.extractedOK)
        #expect(session.docStatus == .extractedSuccessfully)
        #expect(names.allSatisfy { exists(folder, $0) })
    }

    @Test func siblingsAreNotClaimedWhenTheSetIdIsUnverified() throws {
        // Anyone can write a Recovery Set ID into a header; without the parser having
        // recomputed it, only the files the parser itself read are the set's.
        let folder = try stagePar2Set()
        defer { try? FileManager.default.removeItem(at: folder) }
        let full = try Par2Parser.loadSet(anchor: folder.appendingPathComponent("set.par2"))
        let unverified = ParSet(
            kind: .par2, parFiles: [folder.appendingPathComponent("set.par2")],
            setIdentifier: full.setID, setIdentifierVerified: false, baseName: "set")

        let found = ParSetMembers.files(of: unverified).map(\.lastPathComponent)
        #expect(found == ["set.par2"])
    }

    @Test func siblingsMustCarryTheOpenedSetsBaseName() throws {
        // The same Recovery Set ID under another name is another set as far as the sweep is
        // concerned (a re-post, or a hostile set declaring this one's id).
        let folder = try stagePar2Set()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.copyItem(
            at: folder.appendingPathComponent("set.vol0+1.par2"),
            to: folder.appendingPathComponent("other.vol0+1.par2"))
        try FileManager.default.copyItem(
            at: folder.appendingPathComponent("set.par2"),
            to: folder.appendingPathComponent("set-copy.par2"))
        let full = try Par2Parser.loadSet(anchor: folder.appendingPathComponent("set.par2"))
        let anchorOnly = ParSet(
            kind: .par2, parFiles: [folder.appendingPathComponent("set.par2")],
            setIdentifier: full.setID, setIdentifierVerified: true, baseName: "set")

        let found = Set(ParSetMembers.files(of: anchorOnly).map(\.lastPathComponent))
        #expect(found == Set(Self.par2Names))
    }

    @Test func twoPar1SetsOverTheSameFilesAreSweptSeparately() async throws {
        // Identical in-set files give identical PAR1 set hashes; the name keeps them apart.
        let source = Self.fixtures.appendingPathComponent("par1")
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("parcleanup1b-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["archive.par", "archive.p01", "archive.p02", "alpha.dat", "beta.dat"] {
            try FileManager.default.copyItem(
                at: source.appendingPathComponent(name), to: folder.appendingPathComponent(name))
        }
        for ext in ["par", "p01", "p02"] {
            try FileManager.default.copyItem(
                at: folder.appendingPathComponent("archive.\(ext)"),
                to: folder.appendingPathComponent("second.\(ext)"))
        }
        let session = try await openAndVerify(
            folder.appendingPathComponent("archive.par"), endState: .restoredSuccessfully)
        #expect(session.parSet?.setIdentifierVerified == true)

        for ext in ["par", "p01", "p02"] {
            #expect(!exists(folder, "archive.\(ext)"), "archive.\(ext)")
            #expect(exists(folder, "second.\(ext)"), "second.\(ext)")
        }
    }

    @Test func aSymlinkedParFileIsNeverTrashed() async throws {
        // The parser reads through a symlink named like a volume; the sweep must not hand
        // that link to trashItem — every candidate gets the plain-file check.
        let folder = try stagePar2Set()
        let elsewhere = FileManager.default.temporaryDirectory
            .appendingPathComponent("parcleanup-target-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: elsewhere)
        }
        let target = elsewhere.appendingPathComponent("kept.par2")
        try FileManager.default.copyItem(
            at: folder.appendingPathComponent("set.vol3+4.par2"), to: target)
        let link = folder.appendingPathComponent("set.vol7+4.par2")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let session = try await openAndVerify(
            folder.appendingPathComponent("set.par2"), endState: .restoredSuccessfully)
        #expect(
            session.parSet?.parFiles.contains { $0.lastPathComponent == "set.vol7+4.par2" }
                == true, "the parser should have read the link")

        #expect(Self.par2Names.allSatisfy { !exists(folder, $0) })
        #expect(
            (try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) != nil,
            "the symlink must be left in place")
        #expect(FileManager.default.fileExists(atPath: target.path))
    }
}
