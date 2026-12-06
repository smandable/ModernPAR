import Foundation
import ModernPARCore
import Testing

@testable import Par2Kit

/// PAR2 sets whose members live in subfolders of the set's root (v1.3): created through the
/// window's model and the embedded engine, then verified and repaired, plus the reference tool
/// in both directions when Homebrew `par2` is installed. No wall-clock budgets: every engine
/// run here simply waits for its stream to end.
@MainActor
struct SubfolderSetTests {
    nonisolated static let referencePar2 = "/opt/homebrew/bin/par2"

    private func pattern(_ size: Int, seed: UInt32) -> Data {
        var state = seed
        return Data(
            (0..<size).map { _ in
                state = state &* 1_664_525 &+ 1_013_904_223
                return UInt8(truncatingIfNeeded: state >> 24)
            })
    }

    /// root/
    ///   top.bin, Disc 1/Träck 01.bin, Disc 1/Extras/notes é.txt, empty.bin (0 bytes),
    ///   Empty Folder/
    private func makeTree() throws -> (root: URL, contents: [String: Data]) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("subfolder-set-\(UUID().uuidString)")
        let contents: [String: Data] = [
            "top.bin": pattern(30_000, seed: 1),
            "Disc 1/Träck 01.bin": pattern(50_000, seed: 2),
            "Disc 1/Extras/notes é.txt": pattern(20_000, seed: 3),
        ]
        for (path, data) in contents {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        try Data().write(to: root.appendingPathComponent("empty.bin"))
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("Empty Folder"), withIntermediateDirectories: true)
        return (root, contents)
    }

    private func createThroughTheWindowModel(_ root: URL) async throws -> URL {
        let model = CreateModel()
        model.add([root])
        model.options = CreateOptions(redundancyPercent: 40, blockSize: .kilobytes(4))
        let setRoot = try #require(model.root)
        let parFile = setRoot.appendingPathComponent("tree.par2")
        let request = model.makeRequest(parFile: parFile, folderBookmark: nil)
        var events: [EngineEvent] = []
        for await event in EmbeddedEngine().create(request) { events.append(event) }
        #expect(docStatuses(events).contains(.createdSuccessfully))
        return parFile
    }

    private func run(_ anchor: URL, repair: Bool) async throws -> [EngineEvent] {
        let route = SessionRoute(
            mode: .verifyRepair,
            folderBookmark: try? ScopedAccess.bookmark(for: anchor.deletingLastPathComponent()),
            anchorBookmark: try ScopedAccess.bookmark(for: anchor))
        var events: [EngineEvent] = []
        for await event in EmbeddedEngine(repairsAutomatically: repair).run(route) {
            events.append(event)
        }
        return events
    }

    private func docStatuses(_ events: [EngineEvent]) -> [DocStatus] {
        events.compactMap {
            if case .docStatusChanged(let status) = $0 { return status }
            return nil
        }
    }

    /// Final status per row name.
    private func statuses(_ events: [EngineEvent]) -> [String: FileStatus] {
        var names: [UUID: String] = [:]
        var result: [String: FileStatus] = [:]
        for event in events {
            switch event {
            case .filesDiscovered(let files):
                for file in files { names[file.id] = file.name }
            case .fileStatusChanged(let id, let status):
                if let name = names[id] { result[name] = status }
            default:
                break
            }
        }
        return result
    }

    private func blocksNeeded(_ events: [EngineEvent]) -> [String: Int] {
        var names: [UUID: String] = [:]
        var result: [String: Int] = [:]
        for event in events {
            switch event {
            case .filesDiscovered(let files):
                for file in files { names[file.id] = file.name }
            case .fileBlocksNeeded(let id, let blocks):
                if let name = names[id] { result[name] = blocks }
            default:
                break
            }
        }
        return result
    }

    private func reference(_ arguments: [String], in folder: URL) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.referencePar2)
        process.arguments = arguments
        process.currentDirectoryURL = folder
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    // MARK: - Create and verify

    @Test func aTreeIsStoredWithRelativePathsAndVerifiesClean() async throws {
        let tree = try makeTree()
        defer { try? FileManager.default.removeItem(at: tree.root) }
        let anchor = try await createThroughTheWindowModel(tree.root)

        // The recovery files are in the root, and the set records the relative paths.
        let set = try Par2Parser.loadSet(anchor: anchor)
        let names = Set(set.descriptions.values.map(\.asciiName))
        #expect(
            names
                == Set(
                    ["top.bin", "Disc 1/Träck 01.bin", "Disc 1/Extras/notes é.txt"].map {
                        $0.decomposedStringWithCanonicalMapping
                    }))
        #expect(
            set.sourceFiles.allSatisfy {
                $0.deletingLastPathComponent().path == anchor.deletingLastPathComponent().path
            })

        let events = try await run(anchor, repair: false)
        #expect(docStatuses(events).last == .allFilesOK)
        #expect(statuses(events).values.allSatisfy { $0 == .ok })
        #expect(statuses(events).count == 3)
    }

    /// Runs only where the reference tool is installed (a developer Mac with Homebrew par2);
    /// the CI runner has none, and the next test covers the same conventions without it.
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: referencePar2)))
    func theReferenceToolVerifiesASetMadeHere() async throws {
        let tree = try makeTree()
        defer { try? FileManager.default.removeItem(at: tree.root) }
        let anchor = try await createThroughTheWindowModel(tree.root)
        #expect(try reference(["v", anchor.lastPathComponent], in: tree.root) == 0)
    }

    @Test func aSetMadeByTheCommandLineConventionsVerifiesHere() async throws {
        let tree = try makeTree()
        defer { try? FileManager.default.removeItem(at: tree.root) }
        let paths = tree.contents.keys.sorted()
        if FileManager.default.isExecutableFile(atPath: Self.referencePar2) {
            // `par2 c` run in the root with relative paths (its default base path).
            #expect(
                try reference(["c", "-s4096", "-r30", "ref.par2"] + paths, in: tree.root) == 0)
            let events = try await run(tree.root.appendingPathComponent("ref.par2"), repair: false)
            #expect(docStatuses(events).last == .allFilesOK)
        }
        // The engine's own default: base path = the .par2's folder, absolute file paths.
        let anchor = tree.root.appendingPathComponent("cli.par2")
        let files = paths.map { tree.root.appendingPathComponent($0) }
        let created: Bool = await withCheckedContinuation { continuation in
            EngineRunSupport.serialQueue.async {
                let result = Result {
                    try Par2Create.createSet(
                        parFile: anchor, files: files, blockSize: 4096, recoveryBlockCount: 8)
                }
                continuation.resume(returning: (try? result.get()) != nil)
            }
        }
        try #require(created)
        let events = try await run(anchor, repair: false)
        #expect(docStatuses(events).last == .allFilesOK)
        #expect(statuses(events).count == 3)
    }

    // MARK: - Repair

    @Test func aDamagedSubfolderFileAndAMissingSubfolderAreRepaired() async throws {
        let tree = try makeTree()
        defer { try? FileManager.default.removeItem(at: tree.root) }
        let anchor = try await createThroughTheWindowModel(tree.root)

        let damagedPath = "Disc 1/Träck 01.bin"
        let damaged = tree.root.appendingPathComponent(damagedPath)
        var bytes = try Data(contentsOf: damaged)
        for index in 9_000..<13_000 { bytes[index] ^= 0x5A }
        try bytes.write(to: damaged)
        try FileManager.default.removeItem(at: tree.root.appendingPathComponent("Disc 1/Extras"))

        // Verify alone: the roster, the statuses and the Blocks needed column.
        let verify = try await run(anchor, repair: false)
        let verdict = statuses(verify)
        let damagedName = damagedPath.decomposedStringWithCanonicalMapping
        let missingName = "Disc 1/Extras/notes é.txt".decomposedStringWithCanonicalMapping
        #expect(verdict[damagedName] == .recoverableCorrupt)
        #expect(verdict[missingName] == .recoverableMissing)
        #expect(verdict["top.bin"] == .ok)
        #expect(blocksNeeded(verify)[missingName] == 5)
        #expect((blocksNeeded(verify)[damagedName] ?? 0) >= 1)

        let repair = try await run(anchor, repair: true)
        #expect(docStatuses(repair).last == .restoredSuccessfully)
        for (path, data) in tree.contents {
            #expect(try Data(contentsOf: tree.root.appendingPathComponent(path)) == data, "\(path)")
        }
        // The engine keeps the damaged original beside it as `.1`, in its own subfolder.
        #expect(
            FileManager.default.fileExists(
                atPath: tree.root.appendingPathComponent(damagedPath + ".1").path))
    }

    @Test func aFileRenamedInsideItsSubfolderIsFound() async throws {
        let tree = try makeTree()
        defer { try? FileManager.default.removeItem(at: tree.root) }
        let anchor = try await createThroughTheWindowModel(tree.root)
        let original = tree.root.appendingPathComponent("Disc 1/Träck 01.bin")
        try FileManager.default.moveItem(
            at: original, to: tree.root.appendingPathComponent("Disc 1/renamed.bin"))

        let repair = try await run(anchor, repair: true)
        #expect(docStatuses(repair).last?.isGreenEndState == true)
        #expect(try Data(contentsOf: original) == tree.contents["Disc 1/Träck 01.bin"])
    }
}
