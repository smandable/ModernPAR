import Foundation
import Testing

@testable import ModernPARCore

/// The recovery file count option and the build window's recovery-file preview (GitHub issue
/// #2), without the engine. Par2KitTests' RecoveryFileLayoutEngineTests pins the layout
/// against real creates.
@MainActor
struct RecoveryFileLayoutTests {

    // MARK: - The option

    @Test func countDefaultsToAutomaticAndKeepsTheChosenScheme() {
        var options = CreateOptions()
        #expect(options.recoveryFileCount == nil)
        #expect(options.engineScheme == .limited)

        // A chosen count shares the blocks evenly (par2's -n), whatever the size choice...
        options.recoveryFileCount = 5
        #expect(options.effectiveFileScheme == .uniform)
        #expect(options.engineScheme == .uniform)
        #expect(options.fileScheme == .limitToLargest)

        // ...and going back to automatic restores the user's choice.
        options.recoveryFileCount = nil
        #expect(options.engineScheme == .limited)
    }

    @Test func optionsWithoutACountStillDecode() throws {
        // CreateOptions is Codable; data written before the count existed has no such key.
        let old =
            #"{"redundancyPercent":12,"blockSize":{"automatic":{}},"fileScheme":{"uniform":{}}}"#
        let decoded = try JSONDecoder().decode(CreateOptions.self, from: Data(old.utf8))
        #expect(decoded.redundancyPercent == 12)
        #expect(decoded.recoveryFileCount == nil)
    }

    @Test func countIsBoundedByTheRecoveryBlockCount() {
        // 40 KB in 4 KB blocks = 10 source blocks; 50% → 5 recovery blocks.
        let sizes: [UInt64] = [40_960]
        var options = CreateOptions(redundancyPercent: 50, blockSize: .kilobytes(4))
        #expect(options.recoveryBlockCount(fileSizes: sizes) == 5)

        options.recoveryFileCount = 5
        #expect(options.validationErrors(fileSizes: sizes).isEmpty)

        options.recoveryFileCount = 6
        let errors = options.validationErrors(fileSizes: sizes)
        #expect(errors.count == 1)
        #expect(errors.first?.contains("at most 5 recovery files") == true)

        options.recoveryFileCount = 0
        #expect(
            options.validationErrors(fileSizes: sizes) == [
                "The number of recovery files must be at least 1."
            ])

        // No files yet: only the "add a file" error, nothing about blocks.
        options.recoveryFileCount = 9
        #expect(
            options.validationErrors(fileSizes: []) == [
                "Add at least one non-empty file to protect."
            ])
    }

    // MARK: - The layout

    private func plan(
        _ sizes: [UInt64], blockSize: UInt64 = 4096, recovery: Int,
        scheme: RecoveryFileLayout.Scheme, count: Int? = nil
    ) -> Result<RecoveryFileLayout, RecoveryFileLayout.Problem> {
        RecoveryFileLayout.plan(
            files: sizes.enumerated().map { .init(name: "f\($0.offset)", size: $0.element) },
            blockSize: blockSize, recoveryBlockCount: recovery, scheme: scheme, fileCount: count)
    }

    private func blocks(_ result: Result<RecoveryFileLayout, RecoveryFileLayout.Problem>) -> [Int]?
    {
        guard case .success(let layout) = result else { return nil }
        return layout.volumes.map(\.blockCount)
    }

    @Test func automaticCountsFollowTheEngine() {
        // libpar2's own unit tests: 8 → 4 files, 15 → 4, 64 → 7, 127 → 7.
        for (recovery, files) in [(8, 4), (15, 4), (64, 7), (127, 7)] {
            #expect(blocks(plan([1 << 20], recovery: recovery, scheme: .uniform))?.count == files)
        }
        #expect(blocks(plan([1 << 20], recovery: 15, scheme: .variable)) == [1, 2, 4, 8])
        #expect(blocks(plan([1 << 20], recovery: 10, scheme: .uniform)) == [3, 3, 2, 2])
        // Limited: 3 blocks for the largest file, 10 recovery blocks → top volumes of 3.
        #expect(blocks(plan([12_000, 4_000], recovery: 10, scheme: .limited)) == [1, 2, 1, 3, 3])
    }

    @Test func namesArePaddedToTheWidestNumber() throws {
        let layout = try plan([1 << 20], recovery: 12, scheme: .uniform, count: 12).get()
        #expect(layout.volumes.first?.fileName(stem: "set") == "set.vol00+1.par2")
        #expect(layout.volumes.last?.fileName(stem: "set") == "set.vol11+1.par2")
    }

    @Test func impossibleCombinationsAreProblemsNotLayouts() {
        #expect(
            plan([1000], recovery: 3, scheme: .uniform, count: 4)
                == .failure(.tooManyFiles(requested: 4, recoveryBlocks: 3)))
        #expect(
            plan([1000], recovery: 3, scheme: .uniform, count: 0) == .failure(.invalidFileCount(0)))
        #expect(
            plan([1000], recovery: 99, scheme: .variable, count: 32)
                == .failure(.invalidFileCount(32)))
        #expect(plan([0, 0], recovery: 3, scheme: .uniform) == .failure(.noSourceData))
        #expect(
            plan([1000], blockSize: 6, recovery: 3, scheme: .uniform) == .failure(.invalidBlockSize)
        )
    }

    @Test func uniformAcceptsMoreThan31Files() {
        // par2's CLI caps -n at 31 only because its variable scheme overflows; the app's
        // counts are always uniform, which the engine accepts up to the block count.
        #expect(blocks(plan([1 << 20], recovery: 40, scheme: .uniform, count: 40))?.count == 40)
    }

    // MARK: - The window's preview

    private func makeFolder(_ files: [(String, Int)]) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("layoutmodel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, size) in files {
            try Data(repeating: 7, count: size).write(to: dir.appendingPathComponent(name))
        }
        return dir
    }

    @Test func previewIsEmptyBeforeAnyFileIsAdded() {
        let model = CreateModel()
        #expect(model.recoveryLayout == nil)
        #expect(model.recoveryPreview == nil)
        #expect(model.automaticRecoveryFileCount == 0)
        #expect(model.maximumRecoveryFileCount == CreateOptions.maxRecoveryBlocks)
        model.options.recoveryFileCount = 3
        #expect(model.recoveryPreview == nil)
    }

    @Test func previewFollowsTheFilesAndOptions() throws {
        let dir = try makeFolder([("a.bin", 400_000), ("b.bin", 100_000), ("empty", 0)])
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = CreateModel()
        model.add([dir])
        model.options = CreateOptions(redundancyPercent: 10, blockSize: .kilobytes(4))
        // 98 + 25 source blocks; the empty file is left out of the layout.
        #expect(model.layoutSourceFiles.count == 2)
        #expect(model.recoveryBlockCount == 12)
        let automatic = try #require(model.recoveryPreview)
        #expect(automatic.summary.hasPrefix("\(model.automaticRecoveryFileCount) recovery files,"))
        #expect(automatic.detail.contains("index file"))

        // Choosing a count changes the preview at once.
        model.options.recoveryFileCount = 4
        let chosen = try #require(model.recoveryPreview)
        #expect(chosen.summary.hasPrefix("4 recovery files of "))
        #expect(chosen.detail.hasPrefix("3 blocks each"))

        // So do the redundancy...
        model.options.redundancyPercent = 30
        #expect(try model.recoveryLayout?.get().recoveryBlockCount == 37)

        // ...and the file list.
        model.remove(Set(model.items.filter { $0.name == "a.bin" }.map(\.id)))
        #expect(model.recoveryBlockCount == 8)
        #expect(try model.recoveryLayout?.get().volumes.count == 4)

        // A count above the block count is shown as impossible, and blocks Create.
        model.options.recoveryFileCount = 9
        #expect(model.recoveryPreview?.summary == "9 files can’t be filled")
        #expect(model.maximumRecoveryFileCount == 8)
        #expect(!model.canCreate)
    }

    @Test func previewWordingCoversEveryShape() throws {
        let one = try plan([1 << 20], recovery: 1, scheme: .uniform).get()
        let lines = CreateModel.previewLines(for: one)
        #expect(lines.summary.hasPrefix("1 recovery file, "))
        #expect(lines.detail.hasPrefix("1 block, plus a "))

        let varied = try plan([1 << 20], recovery: 15, scheme: .variable).get()
        let variedLines = CreateModel.previewLines(for: varied)
        #expect(variedLines.summary.contains(" to "))
        #expect(variedLines.summary.hasSuffix(" total)"))
        #expect(variedLines.detail.hasPrefix("1 to 8 blocks each"))
    }

    @Test func par1WindowsHaveNoRecoveryFilePreview() throws {
        let dir = try makeFolder([("a.bin", 1000)])
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = CreateModel(kind: .par1)
        model.add([dir])
        #expect(model.recoveryPreview == nil)
    }
}
