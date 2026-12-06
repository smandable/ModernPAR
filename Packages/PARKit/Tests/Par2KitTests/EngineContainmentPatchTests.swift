import Foundation
import ModernPARCore
import Par2Cxx
import Testing

@testable import Par2Kit

/// The engine's own containment (vendor patches 19 and 20), checked straight through the shim
/// with no app-side vet: what the engine does if the app's checks are ever bypassed, or if the
/// folder changes after they ran. A symbolic link that stays inside the set's folder is an
/// honest layout and must work exactly as it did before patch 19.
struct EngineContainmentPatchTests {

    /// Collects engine lines. `beforeTargets` runs from the target-vet hook (after the engine
    /// has worked out its targets, before it opens any); `onLine` runs on the engine thread as
    /// each line is flushed, so it acts at an exact point of the run.
    final class Run: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []
        let beforeTargets: (@Sendable () -> Void)?
        let onLine: (@Sendable (String) -> Void)?

        init(
            beforeTargets: (@Sendable () -> Void)? = nil,
            onLine: (@Sendable (String) -> Void)? = nil
        ) {
            self.beforeTargets = beforeTargets
            self.onLine = onLine
        }

        func append(_ line: String) {
            lock.lock()
            storage.append(line)
            lock.unlock()
            onLine?(line)
        }

        var lines: [String] {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    private func shim(
        anchor: URL, extras: [URL] = [], repair: Bool, run: Run
    ) async -> Par2ShimResult {
        await withCheckedContinuation { done in
            Thread {
                let context = Unmanaged.passUnretained(run).toOpaque()
                let paths = extras.map { strdup($0.path) }
                defer { for path in paths { free(path) } }
                let pointers: [UnsafePointer<CChar>?] = paths.map { UnsafePointer($0) }
                let result = pointers.withUnsafeBufferPointer { buffer in
                    par2shim_repair_vetted(
                        anchor.path, nil, buffer.baseAddress, buffer.count, 0, 0, repair ? 1 : 0,
                        { context, line, _ in
                            guard let context, let line else { return }
                            Unmanaged<Run>.fromOpaque(context).takeUnretainedValue()
                                .append(String(cString: line))
                        }, context, nil, nil,
                        { context, _, _, _ in
                            guard let context else { return 0 }
                            Unmanaged<Run>.fromOpaque(context).takeUnretainedValue()
                                .beforeTargets?()
                            return 0
                        }, context)
                }
                done.resume(returning: result)
            }.start()
        }
    }

    private func scratch(_ tag: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(tag)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func random(_ count: Int) -> Data {
        Data((0..<count).map { _ in UInt8.random(in: .min ... .max) })
    }

    private func contents(_ folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    private func isLink(_ url: URL) -> Bool {
        let type = try? FileManager.default.attributesOfItem(atPath: url.path)[.type]
        return (type as? FileAttributeType) == .typeSymbolicLink
    }

    private func link(_ url: URL, to destination: String) throws {
        try FileManager.default.createSymbolicLink(
            atPath: url.path, withDestinationPath: destination)
    }

    /// Replaces the folder `url` by a link to `destination`, moving its contents there.
    private func swapForLink(_ url: URL, movingTo destination: URL) {
        try? FileManager.default.moveItem(at: url, to: destination)
        try? FileManager.default.createSymbolicLink(at: url, withDestinationURL: destination)
    }

    private func damage(_ url: URL) throws -> Data {
        var data = try Data(contentsOf: url)
        data.replaceSubrange(0..<4096, with: Data(count: 4096))
        try data.write(to: url)
        return data
    }

    /// True for the engine's last line before it renames or creates anything in a repair.
    private static func isLastLineBeforeRepair(_ line: String) -> Bool {
        line.hasSuffix("recovery blocks will be used to repair.")
            || line == "None of the recovery blocks will be used for the repair."
    }

    /// A set in `<root>/set` over `a.bin` and each of `members` (paths below the set folder),
    /// with an empty `<root>/outside` beside it.
    private func stage(_ tag: String, members: [String]) throws -> (
        root: URL, folder: URL, outside: URL, par: URL
    ) {
        let root = try scratch(tag)
        let folder = root.appendingPathComponent("set")
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        var files: [URL] = []
        for name in ["a.bin"] + members {
            let url = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try random(name == "a.bin" ? 40_000 : 20_000).write(to: url)
            files.append(url)
        }
        let par = folder.appendingPathComponent("set.par2")
        try Par2Create.createSet(
            parFile: par, files: files, blockSize: 4096, recoveryBlockCount: 20)
        return (root, folder, outside, par)
    }

    // MARK: - Patch 19: links out of the folder are never followed

    @Test(arguments: [true, false])
    func aRepairNeverWritesThroughALinkedFolder(absolute: Bool) async throws {
        let staged = try stage("link-folder", members: ["link/x.bin"])
        defer { try? FileManager.default.removeItem(at: staged.root) }
        let linkURL = staged.folder.appendingPathComponent("link")
        try FileManager.default.removeItem(at: linkURL)
        try link(linkURL, to: absolute ? staged.outside.path : "../outside")

        let run = Run()
        let result = await shim(anchor: staged.par, repair: true, run: run)
        #expect(try contents(staged.outside).isEmpty)
        #expect(result != PAR2SHIM_SUCCESS)
        #expect(run.lines.contains { $0.contains("symbolic link") })
    }

    @Test func aLinkSwappedInAfterTheChecksIsNotFollowed() async throws {
        // The folder `sub` is real when the engine works out its targets; it becomes a link out
        // of the set before the engine opens any of them, the way a link swapped in by another
        // program after the app's checks would.
        let staged = try stage("link-swap", members: ["sub/x.bin"])
        defer { try? FileManager.default.removeItem(at: staged.root) }
        let sub = staged.folder.appendingPathComponent("sub")
        try FileManager.default.removeItem(at: sub.appendingPathComponent("x.bin"))
        let outside = staged.outside
        let run = Run {
            try? FileManager.default.removeItem(at: sub)
            try? FileManager.default.createSymbolicLink(at: sub, withDestinationURL: outside)
        }

        let result = await shim(anchor: staged.par, repair: true, run: run)
        #expect(isLink(sub))
        #expect(try contents(staged.outside).isEmpty)
        #expect(result != PAR2SHIM_SUCCESS)
    }

    @Test func aLinkOutOfTheFolderAtTheTargetIsNotFollowed() async throws {
        // x.bin is a link to an intact copy outside the set: read through it, the engine would
        // call the member found and vouch for a file the set's folder doesn't hold.
        let staged = try stage("link-target", members: ["x.bin"])
        defer { try? FileManager.default.removeItem(at: staged.root) }
        let x = staged.folder.appendingPathComponent("x.bin")
        let copy = staged.outside.appendingPathComponent("x.bin")
        try FileManager.default.moveItem(at: x, to: copy)
        try FileManager.default.createSymbolicLink(at: x, withDestinationURL: copy)
        let original = try Data(contentsOf: copy)

        let verifyRun = Run()
        let verified = await shim(anchor: staged.par, repair: false, run: verifyRun)
        #expect(verified == PAR2SHIM_REPAIR_POSSIBLE)
        #expect(!verifyRun.lines.contains("Target: \"x.bin\" - found."))
        #expect(verifyRun.lines.contains { $0.contains("x.bin") && $0.contains("symbolic link") })

        _ = await shim(anchor: staged.par, repair: true, run: Run())
        #expect(try Data(contentsOf: copy) == original)
        #expect(try contents(staged.outside) == ["x.bin"])
    }

    // MARK: - Patch 19: every operation at the moment of use

    @Test func aDamagedMemberIsNotMovedAsideThroughALinkSwappedIn() async throws {
        // `sub` becomes a link out of the folder after the verify, right before the repair moves
        // the damaged x.bin aside: that move must not happen in the outside folder.
        let staged = try stage("rename-aside", members: ["sub/x.bin"])
        defer { try? FileManager.default.removeItem(at: staged.root) }
        let sub = staged.folder.appendingPathComponent("sub")
        let damaged = try damage(sub.appendingPathComponent("x.bin"))
        let moved = staged.outside.appendingPathComponent("moved")
        let run = Run(onLine: { line in
            if Self.isLastLineBeforeRepair(line) { swapForLink(sub, movingTo: moved) }
        })

        let result = await shim(anchor: staged.par, repair: true, run: run)
        #expect(isLink(sub))
        #expect(try contents(moved) == ["x.bin"])
        #expect(try Data(contentsOf: moved.appendingPathComponent("x.bin")) == damaged)
        #expect(result != PAR2SHIM_SUCCESS)
    }

    @Test func aFoundCopyIsNotMovedThroughALinkSwappedIn() async throws {
        // x.bin is missing and a complete copy sits in the folder; `sub` becomes a link out of
        // the folder right before the repair moves the copy to sub/x.bin.
        let staged = try stage("rename-onto", members: ["sub/x.bin"])
        defer { try? FileManager.default.removeItem(at: staged.root) }
        let sub = staged.folder.appendingPathComponent("sub")
        let copy = staged.folder.appendingPathComponent("copy.bin")
        try FileManager.default.moveItem(at: sub.appendingPathComponent("x.bin"), to: copy)
        let moved = staged.outside.appendingPathComponent("moved")
        let run = Run(onLine: { line in
            if Self.isLastLineBeforeRepair(line) { swapForLink(sub, movingTo: moved) }
        })

        let result = await shim(anchor: staged.par, extras: [copy], repair: true, run: run)
        #expect(isLink(sub))
        #expect(try contents(moved).isEmpty)
        #expect(FileManager.default.fileExists(atPath: copy.path))
        #expect(result != PAR2SHIM_SUCCESS)
    }

    @Test func aFailedRepairDeletesNothingThroughALinkSwappedIn() async throws {
        // The repair makes sub/x.bin; before it checks the result, `sub` becomes a link to an
        // outside folder holding another x.bin that cannot be read. Reopening the result fails,
        // so the engine deletes what it made: never the outside file.
        let staged = try stage("delete", members: ["sub/x.bin"])
        let target = staged.outside.appendingPathComponent("target")
        let outsideFile = target.appendingPathComponent("x.bin")
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o644], ofItemAtPath: outsideFile.path)
            try? FileManager.default.removeItem(at: staged.root)
        }
        let sub = staged.folder.appendingPathComponent("sub")
        try FileManager.default.removeItem(at: sub.appendingPathComponent("x.bin"))
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let decoy = random(20_000)
        try decoy.write(to: outsideFile)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0], ofItemAtPath: outsideFile.path)
        let aside = staged.folder.appendingPathComponent("sub-made")
        let run = Run(onLine: { line in
            guard line == "Verifying repaired files:" else { return }
            try? FileManager.default.moveItem(at: sub, to: aside)
            try? FileManager.default.createSymbolicLink(at: sub, withDestinationURL: target)
        })

        let result = await shim(anchor: staged.par, repair: true, run: run)
        #expect(isLink(sub))
        #expect(FileManager.default.fileExists(atPath: outsideFile.path))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644], ofItemAtPath: outsideFile.path)
        #expect(try Data(contentsOf: outsideFile) == decoy)
        #expect(result != PAR2SHIM_SUCCESS)
    }

    // MARK: - Patch 19: links that stay inside the folder work as before

    @Test func aMemberThatIsALinkInsideTheFolderVerifiesAndRepairs() async throws {
        let staged = try stage("in-link-member", members: ["x.bin"])
        defer { try? FileManager.default.removeItem(at: staged.root) }
        let x = staged.folder.appendingPathComponent("x.bin")
        let real = staged.folder.appendingPathComponent("data/real.bin")
        try FileManager.default.createDirectory(
            at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = try Data(contentsOf: x)
        try FileManager.default.moveItem(at: x, to: real)
        try link(x, to: "data/real.bin")

        let verifyRun = Run()
        #expect(await shim(anchor: staged.par, repair: false, run: verifyRun) == PAR2SHIM_SUCCESS)
        #expect(verifyRun.lines.contains("Target: \"x.bin\" - found."))

        // Damaged through the link: the repair moves the link aside and writes x.bin.
        _ = try damage(real)
        #expect(await shim(anchor: staged.par, repair: true, run: Run()) == PAR2SHIM_SUCCESS)
        #expect(!isLink(x))
        #expect(try Data(contentsOf: x) == original)
        #expect(isLink(staged.folder.appendingPathComponent("x.bin.1")))
    }

    @Test(arguments: [true, false])
    func aMemberInALinkedFolderInsideTheFolderVerifiesAndRepairs(absolute: Bool) async throws {
        let staged = try stage("in-link-folder", members: ["sub/x.bin"])
        defer { try? FileManager.default.removeItem(at: staged.root) }
        let sub = staged.folder.appendingPathComponent("sub")
        let real = staged.folder.appendingPathComponent("store/real")
        try FileManager.default.createDirectory(
            at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = try Data(contentsOf: sub.appendingPathComponent("x.bin"))
        try FileManager.default.moveItem(at: sub, to: real)
        try link(sub, to: absolute ? real.path : "store/inner/../real")
        if !absolute {
            try FileManager.default.createDirectory(
                at: staged.folder.appendingPathComponent("store/inner"),
                withIntermediateDirectories: true)
        }

        let verifyRun = Run()
        #expect(await shim(anchor: staged.par, repair: false, run: verifyRun) == PAR2SHIM_SUCCESS)
        #expect(verifyRun.lines.contains("Target: \"sub/x.bin\" - found."))

        let damaged = try damage(real.appendingPathComponent("x.bin"))
        #expect(await shim(anchor: staged.par, repair: true, run: Run()) == PAR2SHIM_SUCCESS)
        #expect(isLink(sub))
        #expect(try Data(contentsOf: real.appendingPathComponent("x.bin")) == original)
        #expect(try Data(contentsOf: real.appendingPathComponent("x.bin.1")) == damaged)
    }

    @Test func aCopyFoundInALinkedFolderInsideTheFolderIsMovedIntoPlace() async throws {
        let staged = try stage("in-link-copy", members: ["x.bin"])
        defer { try? FileManager.default.removeItem(at: staged.root) }
        let x = staged.folder.appendingPathComponent("x.bin")
        let store = staged.folder.appendingPathComponent("store")
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        let original = try Data(contentsOf: x)
        try FileManager.default.moveItem(at: x, to: store.appendingPathComponent("copy.bin"))
        try link(staged.folder.appendingPathComponent("linked"), to: "store")
        let extra = staged.folder.appendingPathComponent("linked/copy.bin")

        let result = await shim(anchor: staged.par, extras: [extra], repair: true, run: Run())
        #expect(result == PAR2SHIM_SUCCESS)
        #expect(try Data(contentsOf: x) == original)
        #expect(try contents(store).isEmpty)
    }

    @Test func aMemberLinkedToAnotherFileInTheFolderLeavesThatFileAlone() async throws {
        // x.bin is a link to r.bin, a file in the same folder that is not a member. Through the
        // app (which also hands the engine the folder's other files), the set verifies clean and
        // r.bin keeps its name.
        let staged = try stage("link-to-sibling", members: ["x.bin"])
        defer { try? FileManager.default.removeItem(at: staged.root) }
        let x = staged.folder.appendingPathComponent("x.bin")
        let r = staged.folder.appendingPathComponent("r.bin")
        try FileManager.default.moveItem(at: x, to: r)
        try link(x, to: "r.bin")
        let original = try Data(contentsOf: r)

        let route = SessionRoute(
            mode: .verifyRepair,
            folderBookmark: try? ScopedAccess.bookmark(for: staged.folder),
            anchorBookmark: try ScopedAccess.bookmark(for: staged.par))
        var events: [EngineEvent] = []
        for await event in EmbeddedEngine(repairsAutomatically: true).run(route) {
            events.append(event)
        }
        guard case .finished(.success(let summary))? = events.last else {
            Issue.record("expected a finished run, got \(String(describing: events.last))")
            return
        }
        #expect(summary.stillMissing == 0 && summary.repaired == 0)
        #expect(try Data(contentsOf: r) == original)
        #expect(isLink(x))
    }

    /// Depth 40 is more folders than the walk follows links (32): making folders has its own,
    /// much larger bound.
    @Test(arguments: [2, 40])
    func aRepairStillMakesTheFoldersAMissingMemberNeeds(depth: Int) async throws {
        let path = (1...depth).map { "d\($0)" }.joined(separator: "/") + "/x.bin"
        let staged = try stage("make-folders", members: [path])
        defer { try? FileManager.default.removeItem(at: staged.root) }
        let x = staged.folder.appendingPathComponent(path)
        let original = try Data(contentsOf: x)
        try FileManager.default.removeItem(at: staged.folder.appendingPathComponent("d1"))

        let result = await shim(anchor: staged.par, repair: true, run: Run())
        #expect(result == PAR2SHIM_SUCCESS)
        #expect(try Data(contentsOf: x) == original)
    }

    @Test func aDamagedMemberInASubfolderIsStillRepairedInPlace() async throws {
        let staged = try stage("repair-in-place", members: ["sub/x.bin"])
        defer { try? FileManager.default.removeItem(at: staged.root) }
        let x = staged.folder.appendingPathComponent("sub/x.bin")
        let original = try Data(contentsOf: x)
        let damaged = try damage(x)

        let result = await shim(anchor: staged.par, repair: true, run: Run())
        #expect(result == PAR2SHIM_SUCCESS)
        #expect(try Data(contentsOf: x) == original)
        #expect(try Data(contentsOf: x.appendingPathExtension("1")) == damaged)
    }

    // MARK: - Patch 20: names that are not plain paths

    @Test(arguments: ["sub/..", ".", "sub/./b.bin", "sub//b.bin"])
    func aNameThatIsNotAPlainPathIsRefusedByTheEngine(name: String) async throws {
        let staged = try stage("dot-name", members: ["b.bin"])
        defer { try? FileManager.default.removeItem(at: staged.root) }
        try FileManager.default.createDirectory(
            at: staged.folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Par2Surgery.rewrite(folder: staged.folder) { packet in
            guard packet.type == Par2Surgery.fileDescType,
                Par2Surgery.fileDesc(packet.body).name == "b.bin"
            else { return [packet] }
            var body = Data(packet.body.prefix(56))
            body.append(Data(name.utf8))
            return [Par2Surgery.Packet(type: packet.type, body: body)]
        }
        try FileManager.default.removeItem(at: staged.folder.appendingPathComponent("b.bin"))
        let before = try contents(staged.folder)

        let run = Run()
        let result = await shim(anchor: staged.par, repair: true, run: run)
        #expect(result == PAR2SHIM_LOGIC_ERROR)
        #expect(run.lines.contains { $0.contains("which is not a plain path") })
        #expect(!run.lines.contains { $0.hasPrefix("Target: ") })
        #expect(try contents(staged.folder) == before)
        #expect(try contents(staged.root) == ["outside", "set"])
    }
}
