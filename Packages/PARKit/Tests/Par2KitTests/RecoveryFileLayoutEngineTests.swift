import Foundation
import ModernPARCore
import Par2Cxx
import Testing

@testable import Par2Kit

/// Pins the build window's recovery-file preview (`RecoveryFileLayout`, GitHub issue #2)
/// against what the engine actually writes: every case runs a real create and compares the
/// files on disk — their names (which carry each volume's first block and block count), their
/// number and their exact byte sizes — with the preview. Covers all three engine schemes,
/// automatic and explicit counts, and the edges: one recovery block, a count equal to the
/// block count, a count above it, many files, tiny files and a large set.
struct RecoveryFileLayoutEngineTests {

    // MARK: - Helpers

    /// Deterministic contents (so a failure reproduces).
    private static func pattern(_ size: Int, seed: UInt32) -> Data {
        var state = seed
        return Data(
            (0..<size).map { _ in
                state = state &* 1_664_525 &+ 1_013_904_223
                return UInt8(truncatingIfNeeded: state >> 24)
            })
    }

    private func makeFolder(_ files: [(String, Int)]) throws -> (dir: URL, urls: [URL]) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("layout-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var urls: [URL] = []
        for (index, (name, size)) in files.enumerated() {
            let url = dir.appendingPathComponent(name)
            try Self.pattern(size, seed: UInt32(index + 1)).write(to: url)
            urls.append(url)
        }
        return (dir, urls)
    }

    /// Direct shim calls queue on the engines' serial queue, like EmbeddedEngine's runs (turbo
    /// supports one operation per process at a time).
    private func onEngineQueue<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            EngineRunSupport.serialQueue.async { continuation.resume(returning: body()) }
        }
    }

    private func shimCreate(
        parFile: URL, files: [URL], blockSize: UInt64, recoveryBlocks: Int,
        scheme: RecoveryFileLayout.Scheme, fileCount: Int?
    ) async -> Par2ShimResult {
        let parPath = parFile.path
        let paths = files.map(\.path)
        let shimScheme = EmbeddedEngine.shimScheme(for: scheme)
        return await onEngineQueue {
            let argv: [UnsafePointer<CChar>?] = paths.map { UnsafePointer(strdup($0)) }
            defer {
                for pointer in argv { free(UnsafeMutablePointer(mutating: pointer)) }
            }
            return argv.withUnsafeBufferPointer { buffer in
                par2shim_create(
                    parPath, nil, buffer.baseAddress, paths.count, blockSize,
                    UInt32(recoveryBlocks), shimScheme, UInt32(fileCount ?? 0), 0, 0,
                    nil, nil, nil, nil)
            }
        }
    }

    /// The set's files in `dir` (index + volumes named after `stem`), name → byte size.
    private func writtenFiles(in dir: URL, stem: String) throws -> [String: UInt64] {
        var found: [String: UInt64] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path)
        where name == "\(stem).par2" || (name.hasPrefix("\(stem).vol") && name.hasSuffix(".par2")) {
            let attributes = try FileManager.default.attributesOfItem(
                atPath: dir.appendingPathComponent(name).path)
            found[name] = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        }
        return found
    }

    /// What the preview says the folder will hold, in the same shape.
    private func expectedFiles(_ layout: RecoveryFileLayout, stem: String) -> [String: UInt64] {
        var expected = ["\(stem).par2": layout.indexByteSize]
        for volume in layout.volumes {
            expected[volume.fileName(stem: stem)] = volume.byteSize
        }
        return expected
    }

    private func sourceFiles(_ urls: [URL]) -> [RecoveryFileLayout.SourceFile] {
        urls.map {
            RecoveryFileLayout.SourceFile(
                name: $0.lastPathComponent, size: CreateRequest.sourceFileSize(of: $0) ?? 0)
        }
    }

    /// Plans, creates through the shim, and compares. Returns the layout for extra checks.
    @discardableResult
    private func expectPreviewMatchesEngine(
        _ files: [(String, Int)], blockSize: UInt64, recoveryBlocks: Int,
        scheme: RecoveryFileLayout.Scheme, fileCount: Int? = nil,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> RecoveryFileLayout? {
        let (dir, urls) = try makeFolder(files)
        defer { try? FileManager.default.removeItem(at: dir) }
        let plan = RecoveryFileLayout.plan(
            files: sourceFiles(urls), blockSize: blockSize, recoveryBlockCount: recoveryBlocks,
            scheme: scheme, fileCount: fileCount)
        guard case .success(let layout) = plan else {
            Issue.record("no layout: \(plan)", sourceLocation: sourceLocation)
            return nil
        }
        let parFile = dir.appendingPathComponent("set.par2")
        let result = await shimCreate(
            parFile: parFile, files: urls, blockSize: blockSize, recoveryBlocks: recoveryBlocks,
            scheme: scheme, fileCount: fileCount)
        #expect(result == PAR2SHIM_SUCCESS, sourceLocation: sourceLocation)
        let written = try writtenFiles(in: dir, stem: "set")
        #expect(written == expectedFiles(layout, stem: "set"), sourceLocation: sourceLocation)
        #expect(layout.recoveryBlockCount == recoveryBlocks, sourceLocation: sourceLocation)
        return layout
    }

    // MARK: - The creator packet

    @Test func creatorTextMatchesTheEmbeddedEngineVersion() {
        // Every file's size includes the creator packet; an engine bump changes its text.
        let version = String(cString: par2shim_version())
        #expect(
            RecoveryFileLayout.creatorText
                == "Created by \(version.replacingOccurrences(of: " ", with: " version ")).")
    }

    // MARK: - Automatic counts, every scheme

    @Test(arguments: [RecoveryFileLayout.Scheme.variable, .limited, .uniform])
    func automaticCountMatchesTheEngine(scheme: RecoveryFileLayout.Scheme) async throws {
        let layout = try await expectPreviewMatchesEngine(
            [("a.bin", 300_000), ("b.bin", 120_000), ("c.bin", 7_000)], blockSize: 4096,
            recoveryBlocks: 40, scheme: scheme)
        // 40 blocks → log2-ish count of 6 for variable/uniform.
        if scheme != .limited { #expect(layout?.volumes.count == 6) }
    }

    @Test func limitedSchemeCapsVolumesAtTheLargestFile() async throws {
        // 20 files × 16 blocks, 160 recovery blocks: the top volumes hold exactly 16 blocks
        // (the largest file), the bottom ones double from 1.
        let files = (0..<20).map { ("f\($0).bin", 16 * 4096) }
        let layout = try await expectPreviewMatchesEngine(
            files, blockSize: 4096, recoveryBlocks: 160, scheme: .limited)
        #expect(layout?.mostBlocksPerVolume == 16)
        #expect(layout?.volumes.first?.blockCount == 1)
    }

    @Test(arguments: [RecoveryFileLayout.Scheme.variable, .limited, .uniform])
    func oneRecoveryBlockMakesOneVolume(scheme: RecoveryFileLayout.Scheme) async throws {
        let layout = try await expectPreviewMatchesEngine(
            [("only.bin", 10_000)], blockSize: 4096, recoveryBlocks: 1, scheme: scheme)
        #expect(layout?.volumes.map(\.blockCount) == [1])
    }

    // MARK: - Explicit counts

    @Test(arguments: [1, 3, 7, 13])
    func explicitUniformCountMatchesTheEngine(count: Int) async throws {
        let layout = try await expectPreviewMatchesEngine(
            [("x.bin", 200_000), ("y.bin", 33_333)], blockSize: 4096, recoveryBlocks: 20,
            scheme: .uniform, fileCount: count)
        #expect(layout?.volumes.count == count)
        // Uniform: block counts differ by at most one.
        if let layout {
            #expect((layout.mostBlocksPerVolume ?? 0) - (layout.fewestBlocksPerVolume ?? 0) <= 1)
        }
    }

    @Test func countEqualToTheBlockCountGivesOneBlockPerVolume() async throws {
        let layout = try await expectPreviewMatchesEngine(
            [("x.bin", 50_000)], blockSize: 4096, recoveryBlocks: 9, scheme: .uniform,
            fileCount: 9)
        #expect(layout?.volumes.map(\.blockCount) == Array(repeating: 1, count: 9))
    }

    @Test func countAboveTheBlockCountIsRefusedByBothThePreviewAndTheEngine() async throws {
        let (dir, urls) = try makeFolder([("x.bin", 50_000)])
        defer { try? FileManager.default.removeItem(at: dir) }
        let plan = RecoveryFileLayout.plan(
            files: sourceFiles(urls), blockSize: 4096, recoveryBlockCount: 9, scheme: .uniform,
            fileCount: 10)
        #expect(plan == .failure(.tooManyFiles(requested: 10, recoveryBlocks: 9)))
        let result = await shimCreate(
            parFile: dir.appendingPathComponent("set.par2"), files: urls, blockSize: 4096,
            recoveryBlocks: 9, scheme: .uniform, fileCount: 10)
        #expect(result == PAR2SHIM_INVALID_ARGS)
        #expect(try writtenFiles(in: dir, stem: "set").isEmpty)
    }

    @Test func limitedSchemeIgnoresAnExplicitCountLikeTheEngine() async throws {
        let auto = try await expectPreviewMatchesEngine(
            [("a.bin", 100_000), ("b.bin", 20_000)], blockSize: 4096, recoveryBlocks: 12,
            scheme: .limited)
        let explicit = try await expectPreviewMatchesEngine(
            [("a.bin", 100_000), ("b.bin", 20_000)], blockSize: 4096, recoveryBlocks: 12,
            scheme: .limited, fileCount: 2)
        #expect(auto?.volumes == explicit?.volumes)
    }

    @Test func variableSchemeWithAnExplicitCountMatchesTheEngine() async throws {
        // The app never sends this (a chosen count is always uniform), but the mirror covers
        // it: 5 blocks over 4 files doubles 1, 2, then runs out — 1, 2, 2, 0.
        let layout = try await expectPreviewMatchesEngine(
            [("v.bin", 40_000)], blockSize: 4096, recoveryBlocks: 5, scheme: .variable,
            fileCount: 4)
        #expect(layout?.volumes.map(\.blockCount) == [1, 2, 2, 0])

        // Over 5 files two volumes would both be "vol5+0"; the engine refuses the second.
        let (dir, urls) = try makeFolder([("v.bin", 40_000)])
        defer { try? FileManager.default.removeItem(at: dir) }
        let plan = RecoveryFileLayout.plan(
            files: sourceFiles(urls), blockSize: 4096, recoveryBlockCount: 5, scheme: .variable,
            fileCount: 5)
        #expect(plan == .failure(.conflictingFileNames))
        let result = await shimCreate(
            parFile: dir.appendingPathComponent("set.par2"), files: urls, blockSize: 4096,
            recoveryBlocks: 5, scheme: .variable, fileCount: 5)
        #expect(result != PAR2SHIM_SUCCESS)
    }

    // MARK: - Shapes of file set

    @Test(arguments: [RecoveryFileLayout.Scheme.variable, .limited, .uniform])
    func manySourceFilesWithVariedNames(scheme: RecoveryFileLayout.Scheme) async throws {
        // 60 files of assorted sizes and name lengths (name padding is part of every file's
        // size), including a non-ASCII name.
        var files = (0..<59).map { index in
            (String(repeating: "n", count: 1 + index % 9) + "\(index).dat", 1 + index * 2_917)
        }
        files.append(("Résumé – ünïcode.txt", 12_345))
        try await expectPreviewMatchesEngine(
            files, blockSize: 2048, recoveryBlocks: 77, scheme: scheme)
        try await expectPreviewMatchesEngine(
            files, blockSize: 2048, recoveryBlocks: 77, scheme: .uniform, fileCount: 11)
    }

    @Test(arguments: [RecoveryFileLayout.Scheme.variable, .limited, .uniform])
    func tinyFiles(scheme: RecoveryFileLayout.Scheme) async throws {
        // Files smaller than one 4-byte block; each is still one block.
        try await expectPreviewMatchesEngine(
            [("a", 1), ("bb", 2), ("ccc", 3), ("dddd", 4), ("eeeee", 5)], blockSize: 4,
            recoveryBlocks: 3, scheme: scheme)
    }

    @Test func largeSetWithManyBlocks() async throws {
        // 16384 source blocks and 4096 recovery blocks — wide volume names and big critical
        // packets, copied many times into each volume.
        let layout = try await expectPreviewMatchesEngine(
            [("big.bin", 65_536)], blockSize: 4, recoveryBlocks: 4096, scheme: .uniform)
        #expect(layout?.volumes.count == 13)
        try await expectPreviewMatchesEngine(
            [("big.bin", 65_536)], blockSize: 4, recoveryBlocks: 4096, scheme: .limited)
        try await expectPreviewMatchesEngine(
            [("big.bin", 65_536)], blockSize: 4, recoveryBlocks: 4096, scheme: .uniform,
            fileCount: 100)
    }

    // MARK: - Through the app's create path

    private func collect(_ stream: AsyncStream<EngineEvent>) async -> [EngineEvent] {
        var events: [EngineEvent] = []
        for await event in stream { events.append(event) }
        return events
    }

    private func finalResult(_ events: [EngineEvent]) -> Result<OperationSummary, EngineError>? {
        for event in events.reversed() {
            if case .finished(let result) = event { return result }
        }
        return nil
    }

    private func appCreate(dir: URL, urls: [URL], options: CreateOptions) async
        -> [EngineEvent]
    {
        let parFile = dir.appendingPathComponent("set.par2")
        return await collect(
            EmbeddedEngine().create(
                CreateRequest(
                    parFile: parFile, files: urls, options: options,
                    folderBookmark: try? ScopedAccess.bookmark(for: dir))))
    }

    @Test(arguments: [
        CreateOptions(redundancyPercent: 10),
        CreateOptions(redundancyPercent: 25, fileScheme: .uniform),
        CreateOptions(redundancyPercent: 10, recoveryFileCount: 4),
        CreateOptions(redundancyPercent: 5, blockSize: .kilobytes(16), recoveryFileCount: 1),
        // A count with "limit to largest" chosen: the count wins and the files are uniform.
        CreateOptions(
            redundancyPercent: 30, blockSize: .kilobytes(8), fileScheme: .limitToLargest,
            recoveryFileCount: 6),
    ])
    func appCreateWritesWhatTheOptionsPreview(options: CreateOptions) async throws {
        let (dir, urls) = try makeFolder([
            ("movie.mkv", 1_500_000), ("notes.txt", 9_000), ("empty.txt", 0),
            ("photo.jpg", 420_000),
        ])
        defer { try? FileManager.default.removeItem(at: dir) }
        // The window previews the members the engine will get: the empty file is left out.
        let members = sourceFiles(urls).filter { $0.size > 0 }
        guard case .success(let layout) = options.recoveryLayout(files: members) else {
            Issue.record("no layout for \(options)")
            return
        }
        if let count = options.recoveryFileCount { #expect(layout.volumes.count == count) }
        let events = await appCreate(dir: dir, urls: urls, options: options)
        guard case .success = finalResult(events) else {
            Issue.record("create failed: \(String(describing: finalResult(events)))")
            return
        }
        #expect(try writtenFiles(in: dir, stem: "set") == expectedFiles(layout, stem: "set"))
    }

    @Test func appCreateRefusesMoreFilesThanBlocksWithAClearMessage() async throws {
        let (dir, urls) = try makeFolder([("x.bin", 40_000)])
        defer { try? FileManager.default.removeItem(at: dir) }
        // 10 blocks of 4 KiB at 10% = 1 recovery block; 3 files cannot be filled.
        let options = CreateOptions(
            redundancyPercent: 10, blockSize: .kilobytes(4), recoveryFileCount: 3)
        #expect(
            options.validationErrors(fileSizes: [40_000]).contains {
                $0.contains("only 1 recovery block")
            })
        let events = await appCreate(dir: dir, urls: urls, options: options)
        guard case .failure = finalResult(events) else {
            Issue.record("create should fail")
            return
        }
        #expect(
            events.contains {
                if case .logLine(let line) = $0 {
                    return line.contains("3 recovery file(s) were requested")
                }
                return false
            })
        #expect(try writtenFiles(in: dir, stem: "set").isEmpty)
    }

    // MARK: - End to end

    @Test func setWithAnExplicitCountVerifiesCleanAndRepairsDamage() async throws {
        let (dir, urls) = try makeFolder([("data.bin", 2 << 20), ("more.bin", 700_000)])
        defer { try? FileManager.default.removeItem(at: dir) }
        let parFile = dir.appendingPathComponent("set.par2")
        let options = CreateOptions(
            redundancyPercent: 20, blockSize: .kilobytes(32), recoveryFileCount: 5)

        let created = await appCreate(dir: dir, urls: urls, options: options)
        guard case .success = finalResult(created) else {
            Issue.record("create failed: \(String(describing: finalResult(created)))")
            return
        }
        let volumes = try writtenFiles(in: dir, stem: "set").keys.filter { $0.contains(".vol") }
        #expect(volumes.count == 5)

        let route = SessionRoute(
            mode: .verifyRepair,
            folderBookmark: try? ScopedAccess.bookmark(for: dir),
            anchorBookmark: try ScopedAccess.bookmark(for: parFile))
        let verify = await collect(EmbeddedEngine().run(route))
        #expect(
            verify.contains {
                if case .docStatusChanged(.allFilesOK) = $0 { return true }
                return false
            }, "the new set should verify clean")

        // Damage 8 of data.bin's 64 blocks (the set has 20% ≈ 18 recovery blocks), repair.
        let victim = urls[0]
        let original = try Data(contentsOf: victim)
        var damaged = original
        for block in 0..<8 { damaged[block * 32_768 + 100] ^= 0xFF }
        try damaged.write(to: victim)

        let repair = await collect(EmbeddedEngine().run(route))
        guard case .success(let summary)? = finalResult(repair) else {
            Issue.record("repair failed: \(String(describing: finalResult(repair)))")
            return
        }
        #expect(summary.repaired == 1)
        #expect(try Data(contentsOf: victim) == original)
    }
}
