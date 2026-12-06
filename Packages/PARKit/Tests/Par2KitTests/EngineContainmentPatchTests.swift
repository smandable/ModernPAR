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
    private func stage(_ tag: String, members: [String], folderName: String = "set") async throws
        -> (
            root: URL, folder: URL, outside: URL, par: URL
        )
    {
        let root = try scratch(tag)
        let folder = root.appendingPathComponent(folderName)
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
        try await Par2Create.createSet(
            parFile: par, files: files, blockSize: 4096, recoveryBlockCount: 20)
        return (root, folder, outside, par)
    }

    // MARK: - Patch 19: links out of the folder are never followed

    /// Every way a folder link can lead out: absolute, relative, back in and out again, and
    /// out through a link beside the folder.
    @Test(arguments: ["absolute", "relative", "inAndOut", "besideTheFolder"])
    func aRepairNeverWritesThroughALinkedFolder(style: String) async throws {
        let staged = try await stage("link-folder", members: ["link/x.bin"])
        defer { try? FileManager.default.removeItem(at: staged.root) }
        let linkURL = staged.folder.appendingPathComponent("link")
        try FileManager.default.removeItem(at: linkURL)
        try link(staged.root.appendingPathComponent("beside"), to: "outside")
        let destination =
            switch style {
            case "absolute": staged.outside.path
            case "relative": "../outside"
            case "inAndOut": staged.folder.path + "/../outside"
            default: staged.root.path + "/beside"
            }
        try link(linkURL, to: destination)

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
        let staged = try await stage("link-swap", members: ["sub/x.bin"])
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
        // call the member found and vouch for a file the set's folder doesn't hold. The run is
        // refused before any target is opened, with the reason (not "missing").
        let staged = try await stage("link-target", members: ["x.bin"])
        defer { try? FileManager.default.removeItem(at: staged.root) }
        let x = staged.folder.appendingPathComponent("x.bin")
        let copy = staged.outside.appendingPathComponent("x.bin")
        try FileManager.default.moveItem(at: x, to: copy)
        try FileManager.default.createSymbolicLink(at: x, withDestinationURL: copy)
        let original = try Data(contentsOf: copy)

        let verifyRun = Run()
        let verified = await shim(anchor: staged.par, repair: false, run: verifyRun)
        #expect(verified == PAR2SHIM_LOGIC_ERROR)
        #expect(!verifyRun.lines.contains { $0.hasPrefix("Target: ") })
        #expect(
            verifyRun.lines.contains {
                $0.contains("\"x.bin\", which cannot be used") && $0.contains("symbolic link")
            })

        let repairRun = Run()
        #expect(
            await shim(anchor: staged.par, repair: true, run: repairRun) == PAR2SHIM_LOGIC_ERROR)
        #expect(try contents(staged.folder).filter { $0.hasSuffix(".1") }.isEmpty)
        #expect(try Data(contentsOf: copy) == original)
        #expect(try contents(staged.outside) == ["x.bin"])
    }

    // MARK: - Patch 19: every operation at the moment of use

    @Test func aDamagedMemberIsNotMovedAsideThroughALinkSwappedIn() async throws {
        // `sub` becomes a link out of the folder after the verify, right before the repair moves
        // the damaged x.bin aside: that move must not happen in the outside folder.
        let staged = try await stage("rename-aside", members: ["sub/x.bin"])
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
        let staged = try await stage("rename-onto", members: ["sub/x.bin"])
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

    /// Repairs `par` in the helper CLI, allowed `openFiles` open files: run as its own
    /// process, so the test process keeps its own limit.
    private func helperRepair(_ par: URL, openFiles: Int) throws -> (status: Int32, text: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c", "ulimit -n \(openFiles) && exec \"$0\" r -q -t1 -T1 \"$1\"",
            HelperProcessEngineTests.helperURL.path, par.path,
        ]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private static let deepPath = (1...60).map { "d\($0)" }.joined(separator: "/") + "/x.bin"

    @Test func aDeepMemberRepairsWithFewDescriptorsToSpare() async throws {
        // The walk down to a member holds only a few folders open at a time, so a member sixty
        // folders down still verifies and repairs in a process allowed 40 open files.
        let staged = try await stage("deep", members: [Self.deepPath])
        defer { try? FileManager.default.removeItem(at: staged.root) }
        let member = staged.folder.appendingPathComponent(Self.deepPath)
        let original = try Data(contentsOf: member)
        _ = try damage(member)

        let run = try helperRepair(staged.par, openFiles: 40)
        #expect(run.status == 0, "\(run.text)")
        #expect(try Data(contentsOf: member) == original)
    }

    @Test func aLinkInThroughAnAliasOfADeepFolderHoldsFewDescriptors() async throws {
        // x.bin is an absolute link to an alias, outside the set's folder, of a folder sixty
        // levels down inside it. Finding that the alias leads back in climbs sixty folders;
        // the walk keeps only a few of them open, so it works in a process allowed 40 files.
        let staged = try await stage("deep-alias", members: ["x.bin"])
        defer { try? FileManager.default.removeItem(at: staged.root) }
        let deep = (1...60).map { "d\($0)" }.joined(separator: "/")
        let folder = staged.folder.appendingPathComponent(deep)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let x = staged.folder.appendingPathComponent("x.bin")
        try FileManager.default.moveItem(at: x, to: folder.appendingPathComponent("real.bin"))
        let alias = staged.outside.appendingPathComponent("alias")
        try link(alias, to: folder.path)
        try link(x, to: alias.appendingPathComponent("real.bin").path)

        let run = try helperRepair(staged.par, openFiles: 40)
        #expect(run.status == 0, "\(run.text)")
        #expect(run.text.contains("All files are correct"))
    }

    @Test func aLinkBackInThroughAFolderThatCannotBeOpenedSaysSo() async throws {
        // x.bin links through `locked`, outside the set's folder and unreadable, to a link back
        // into the set. The walk cannot tell whether it comes back in, and says why, rather
        // than that it leads out.
        guard getuid() != 0 else { return }  // root reads any folder
        let staged = try await stage("locked-hop", members: ["x.bin"])
        let locked = staged.outside.appendingPathComponent("locked")
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: staged.root)
        }
        let data = staged.folder.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        let x = staged.folder.appendingPathComponent("x.bin")
        try FileManager.default.moveItem(at: x, to: data.appendingPathComponent("real.bin"))
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try link(locked.appendingPathComponent("back"), to: staged.folder.path)
        try link(x, to: locked.appendingPathComponent("back/data/real.bin").path)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)

        let run = Run()
        let result = await shim(anchor: staged.par, repair: false, run: run)
        #expect(result == PAR2SHIM_LOGIC_ERROR)
        let reason = "a folder on the way could not be opened (Permission denied)"
        #expect(
            run.lines.contains { $0.contains("\"x.bin\", which cannot be used: \(reason)") },
            "\(run.lines)")
    }

    @Test func onAVolumeThatCannotRenameExclusivelyMovingAsideSkipsANameAlreadyThere() async throws
    {
        // The helper's exclusive rename fails as on exFAT, FAT and SMB. Moving the damaged
        // y.bin aside falls back to a plain rename after the no-follow probe, which skips the
        // y.bin.1 already there: the repair completes and y.bin.1 is untouched.
        let staged = try await stage("no-exclusive-rename", members: ["y.bin"])
        defer { try? FileManager.default.removeItem(at: staged.root) }
        let y = staged.folder.appendingPathComponent("y.bin")
        let original = try Data(contentsOf: y)
        let damaged = try damage(y)
        let kept = Data("someone's own file".utf8)
        try kept.write(to: staged.folder.appendingPathComponent("y.bin.1"))

        let process = Process()
        process.executableURL = HelperProcessEngineTests.helperURL
        process.arguments = ["r", "-q", staged.par.path]
        process.environment = ["MODERNPAR_TEST_NO_EXCLUSIVE_RENAME": "1"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let text = String(
            decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()

        #expect(process.terminationStatus == 0, "\(text)")
        #expect(text.contains("test: exclusive rename unsupported"))
        #expect(try Data(contentsOf: y) == original)
        #expect(try Data(contentsOf: staged.folder.appendingPathComponent("y.bin.1")) == kept)
        #expect(try Data(contentsOf: staged.folder.appendingPathComponent("y.bin.2")) == damaged)
    }

    /// A set over a.bin and a.bin.1 with a.bin damaged and a.bin.1's data under copy.bin: the
    /// name a.bin would be moved aside to on disk is free, but the repair fills it later.
    private func stageAsideOntoAMember() async throws -> (
        root: URL, folder: URL, par: URL, copy: URL, damaged: Data, original: Data, member: Data
    ) {
        let staged = try await stage("aside-onto-member", members: ["a.bin.1"])
        let a = staged.folder.appendingPathComponent("a.bin")
        let original = try Data(contentsOf: a)
        let member = try Data(contentsOf: staged.folder.appendingPathComponent("a.bin.1"))
        let copy = staged.folder.appendingPathComponent("copy.bin")
        try FileManager.default.moveItem(
            at: staged.folder.appendingPathComponent("a.bin.1"), to: copy)
        let damaged = try damage(a)
        return (staged.root, staged.folder, staged.par, copy, damaged, original, member)
    }

    @Test func aDamagedFileIsNeverMovedAsideToANameTheSetFillsLater() async throws {
        let staged = try await stageAsideOntoAMember()
        defer { try? FileManager.default.removeItem(at: staged.root) }
        let run = Run()

        let result = await shim(anchor: staged.par, extras: [staged.copy], repair: true, run: run)

        #expect(result == PAR2SHIM_SUCCESS, "\(run.lines)")
        let folder = staged.folder
        #expect(try Data(contentsOf: folder.appendingPathComponent("a.bin")) == staged.original)
        #expect(try Data(contentsOf: folder.appendingPathComponent("a.bin.1")) == staged.member)
        #expect(try Data(contentsOf: folder.appendingPathComponent("a.bin.2")) == staged.damaged)
    }

    @Test func onAVolumeThatCannotRenameExclusivelyNoSetNameIsUsedToMoveAside() async throws {
        // The same, in the helper with its exclusive rename failing as on exFAT, FAT and SMB:
        // both the move aside and the move into place take the fallback.
        let staged = try await stageAsideOntoAMember()
        defer { try? FileManager.default.removeItem(at: staged.root) }

        let process = Process()
        process.executableURL = HelperProcessEngineTests.helperURL
        process.arguments = ["r", "-q", staged.par.path, staged.copy.path]
        process.environment = ["MODERNPAR_TEST_NO_EXCLUSIVE_RENAME": "1"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let text = String(
            decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()

        #expect(process.terminationStatus == 0, "\(text)")
        #expect(text.contains("test: exclusive rename unsupported"))
        let folder = staged.folder
        #expect(try Data(contentsOf: folder.appendingPathComponent("a.bin")) == staged.original)
        #expect(try Data(contentsOf: folder.appendingPathComponent("a.bin.1")) == staged.member)
        #expect(try Data(contentsOf: folder.appendingPathComponent("a.bin.2")) == staged.damaged)
    }

    @Test(arguments: [true, false])
    func aFoundCopyIsNeverMovedOntoAFileThatAppearedAtItsName(exclusiveRename: Bool) async throws {
        // x.bin is missing and a complete copy sits in the folder. In the helper, a file is
        // written at x.bin right before the copy is moved there (after every check), on a
        // volume that renames exclusively and on one that cannot. It is never replaced.
        let staged = try await stage("rename-into-place", members: ["x.bin"])
        defer { try? FileManager.default.removeItem(at: staged.root) }
        let x = staged.folder.appendingPathComponent("x.bin")
        let copy = staged.folder.appendingPathComponent("copy.bin")
        let member = try Data(contentsOf: x)
        try FileManager.default.moveItem(at: x, to: copy)

        let process = Process()
        process.executableURL = HelperProcessEngineTests.helperURL
        process.arguments = ["r", "-q", staged.par.path, copy.path]
        var environment = ["MODERNPAR_TEST_RACE_RENAME": "1"]
        if !exclusiveRename { environment["MODERNPAR_TEST_NO_EXCLUSIVE_RENAME"] = "1" }
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let text = String(
            decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()

        #expect(process.terminationStatus != 0, "\(text)")
        #expect(text.contains("cannot be renamed to") && text.contains("File exists"), "\(text)")
        #expect(try Data(contentsOf: x) == Data("written meanwhile\n".utf8))
        #expect(try Data(contentsOf: copy) == member)
    }

    @Test func runningOutOfDescriptorsRefusesTheRunWithTheReason() async throws {
        // Allowed 9 open files, the engine can read the recovery files but not walk down to the
        // member: it says why and stops before anything is moved, never calling it missing.
        let staged = try await stage("deep-starved", members: [Self.deepPath])
        defer { try? FileManager.default.removeItem(at: staged.root) }
        let member = staged.folder.appendingPathComponent(Self.deepPath)
        let damaged = try damage(member)

        let run = try helperRepair(staged.par, openFiles: 9)
        #expect(run.status == 7, "\(run.text)")  // eLogicError
        #expect(run.text.contains("which cannot be used: a folder on the way could not be opened"))
        #expect(!run.text.contains("missing"))
        #expect(try contents(member.deletingLastPathComponent()) == ["x.bin"])
        #expect(try Data(contentsOf: member) == damaged)
    }

    @Test func anExtraFileSwappedForALinkOutOfTheFolderIsNotRead() async throws {
        // x.bin is missing and its data sits outside the folder. The run is given extra.bin, an
        // ordinary file in the folder; as the engine starts on the extra files, extra.bin
        // becomes a link to the outside copy. The engine must not read it there.
        let staged = try await stage("extra-swap", members: ["x.bin"])
        defer { try? FileManager.default.removeItem(at: staged.root) }
        let copy = staged.outside.appendingPathComponent("copy.bin")
        try FileManager.default.moveItem(
            at: staged.folder.appendingPathComponent("x.bin"), to: copy)
        let extra = staged.folder.appendingPathComponent("extra.bin")
        try random(20_000).write(to: extra)
        let run = Run(onLine: { line in
            if line == "Scanning extra files:" {
                try? FileManager.default.removeItem(at: extra)
                try? FileManager.default.createSymbolicLink(at: extra, withDestinationURL: copy)
            }
        })

        _ = await shim(anchor: staged.par, extras: [extra], repair: false, run: run)
        #expect(isLink(extra))
        #expect(!run.lines.contains { $0.contains("is a match for \"x.bin\"") })
        #expect(
            run.lines.contains {
                $0.hasPrefix("Refusing to use ") && $0.contains("extra.bin")
            })
    }

    @Test func aFailedRepairDeletesNothingThroughALinkSwappedIn() async throws {
        // The repair makes sub/x.bin; before it checks the result, `sub` becomes a link to an
        // outside folder holding another x.bin that cannot be read. Reopening the result fails,
        // so the engine deletes what it made: never the outside file.
        let staged = try await stage("delete", members: ["sub/x.bin"])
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

    @Test func aFailedRepairDeletesOnlyTheFileItMadeWhenAFolderBecomesALinkInside() async throws {
        // As above, but `sub` becomes a link to another folder of the set, `other`, holding
        // its own x.bin that cannot be read. The walk may follow that link (it stays inside),
        // but the file it reaches is not the one the run made, so it is left alone.
        let staged = try await stage("delete-inside", members: ["sub/x.bin"])
        let other = staged.folder.appendingPathComponent("other")
        let otherFile = other.appendingPathComponent("x.bin")
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o644], ofItemAtPath: otherFile.path)
            try? FileManager.default.removeItem(at: staged.root)
        }
        let sub = staged.folder.appendingPathComponent("sub")
        try FileManager.default.removeItem(at: sub.appendingPathComponent("x.bin"))
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let decoy = random(20_000)
        try decoy.write(to: otherFile)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: otherFile.path)
        let aside = staged.folder.appendingPathComponent("sub-made")
        let run = Run(onLine: { line in
            guard line == "Verifying repaired files:" else { return }
            try? FileManager.default.moveItem(at: sub, to: aside)
            try? FileManager.default.createSymbolicLink(
                atPath: sub.path, withDestinationPath: "other")
        })

        let result = await shim(anchor: staged.par, repair: true, run: run)
        #expect(result != PAR2SHIM_SUCCESS)
        #expect(isLink(sub))
        #expect(
            run.lines.contains {
                $0.hasSuffix("/set/sub/x.bin: it is no longer the file this run made")
            },
            "\(run.lines)")
        #expect(FileManager.default.fileExists(atPath: otherFile.path))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644], ofItemAtPath: otherFile.path)
        #expect(try Data(contentsOf: otherFile) == decoy)
    }

    // MARK: - Patch 19: links that stay inside the folder work as before

    @Test func aMemberThatIsALinkInsideTheFolderVerifiesAndRepairs() async throws {
        let staged = try await stage("in-link-member", members: ["x.bin"])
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
        let staged = try await stage("in-link-folder", members: ["sub/x.bin"])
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
        let staged = try await stage("in-link-copy", members: ["x.bin"])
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
        let staged = try await stage("link-to-sibling", members: ["x.bin"])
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
        let staged = try await stage("make-folders", members: [path])
        defer { try? FileManager.default.removeItem(at: staged.root) }
        let x = staged.folder.appendingPathComponent(path)
        let original = try Data(contentsOf: x)
        try FileManager.default.removeItem(at: staged.folder.appendingPathComponent("d1"))

        let result = await shim(anchor: staged.par, repair: true, run: Run())
        #expect(result == PAR2SHIM_SUCCESS)
        #expect(try Data(contentsOf: x) == original)
    }

    @Test(arguments: ["fileInTheWay", "folderCannotBeSearched"])
    func aFolderOnTheWayThatCannotBeUsedStopsTheRepairBeforeAnythingIsMoved(
        what: String
    ) async throws {
        // sub/x.bin is missing and a.bin is damaged; `sub` is a file, or a folder without
        // search permission, so sub/x.bin can never be made. The repair must say so before it
        // moves a.bin aside.
        if what == "folderCannotBeSearched" && getuid() == 0 { return }
        let staged = try await stage("folder-on-the-way", members: ["sub/x.bin"])
        let sub = staged.folder.appendingPathComponent("sub")
        defer {
            chmod(sub.path, 0o755)
            try? FileManager.default.removeItem(at: staged.root)
        }
        try FileManager.default.removeItem(at: sub.appendingPathComponent("x.bin"))
        if what == "fileInTheWay" {
            try FileManager.default.removeItem(at: sub)
            try Data("not a folder".utf8).write(to: sub)
        } else {
            #expect(chmod(sub.path, 0o600) == 0)
        }
        let a = staged.folder.appendingPathComponent("a.bin")
        let damaged = try damage(a)
        let before = try contents(staged.folder)
        let run = Run()

        let result = await shim(anchor: staged.par, repair: true, run: run)

        #expect(result == PAR2SHIM_FILE_IO_ERROR, "\(run.lines)")
        let reason =
            what == "fileInTheWay"
            ? "something that is not a folder is in the way of a folder it goes in"
            : "a folder on the way could not be opened (Permission denied)"
        #expect(
            run.lines.contains {
                $0.contains("\"sub/x.bin\", which cannot be made in the set's folder: \(reason)")
            }, "\(run.lines)")
        #expect(try contents(staged.folder) == before)
        #expect(try Data(contentsOf: a) == damaged)
    }

    @Test func aDamagedMemberInASubfolderIsStillRepairedInPlace() async throws {
        let staged = try await stage("repair-in-place", members: ["sub/x.bin"])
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
        let staged = try await stage("dot-name", members: ["b.bin"])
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

    // MARK: - Patch 19: links the app accepts, the engine follows too

    /// How a member link inside the folder is spelled. Each reaches `data/real.bin` in the set's
    /// folder; the app accepts all of them (it resolves with realpath).
    enum InFolderSpelling: String, CaseIterable, Sendable {
        case outAndBack, otherCase, throughAlias, otherNormalization
        case throughSubfolderAlias, throughOutsideLinkToTheFile

        var folderName: String { self == .otherNormalization ? "caf\u{E9}" : "set" }

        func destination(root: URL) -> String {
            switch self {
            case .outAndBack: return "../set/data/real.bin"
            case .otherCase: return root.path + "/SET/data/real.bin"
            case .throughAlias: return root.path + "/alias/data/real.bin"
            case .otherNormalization: return root.path + "/cafe\u{301}/data/real.bin"
            case .throughSubfolderAlias: return root.path + "/data-alias/real.bin"
            case .throughOutsideLinkToTheFile: return root.path + "/file-alias"
            }
        }
    }

    private func runThroughApp(_ par: URL, folder: URL, repair: Bool) async throws -> [EngineEvent]
    {
        let route = SessionRoute(
            mode: .verifyRepair, folderBookmark: try? ScopedAccess.bookmark(for: folder),
            anchorBookmark: try ScopedAccess.bookmark(for: par), autoRepair: repair)
        var events: [EngineEvent] = []
        for await event in EmbeddedEngine(repairsAutomatically: repair).run(route) {
            events.append(event)
        }
        return events
    }

    @Test(arguments: InFolderSpelling.allCases)
    func aMemberLinkedInsideTheFolderAnyWayTheAppAcceptsVerifiesAndRepairs(
        spelling: InFolderSpelling
    ) async throws {
        let staged = try await stage(
            "spelled-\(spelling.rawValue)", members: ["x.bin"], folderName: spelling.folderName)
        defer { try? FileManager.default.removeItem(at: staged.root) }
        // Links beside the set's folder, outside it, pointing back in.
        try link(staged.root.appendingPathComponent("alias"), to: spelling.folderName)
        try link(
            staged.root.appendingPathComponent("data-alias"), to: spelling.folderName + "/data")
        try link(
            staged.root.appendingPathComponent("file-alias"),
            to: spelling.folderName + "/data/real.bin")
        let x = staged.folder.appendingPathComponent("x.bin")
        let real = staged.folder.appendingPathComponent("data/real.bin")
        try FileManager.default.createDirectory(
            at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = try Data(contentsOf: x)
        try FileManager.default.moveItem(at: x, to: real)
        try link(x, to: spelling.destination(root: staged.root))

        let verified = try await runThroughApp(staged.par, folder: staged.folder, repair: false)
        guard case .finished(.success(let summary))? = verified.last else {
            Issue.record("verify: \(String(describing: verified.last))")
            return
        }
        #expect(summary.stillMissing == 0)
        #expect(
            verified.contains {
                if case .docStatusChanged(.allFilesOK) = $0 { true } else { false }
            })

        _ = try damage(real)
        let repaired = try await runThroughApp(staged.par, folder: staged.folder, repair: true)
        guard case .finished(.success)? = repaired.last else {
            Issue.record("repair: \(String(describing: repaired.last))")
            return
        }
        #expect(!isLink(x))
        #expect(try Data(contentsOf: x) == original)
    }

    // MARK: - Patch 19: a refusal comes before anything is moved

    @Test func aTargetTheEngineRefusesStopsTheRunBeforeAnythingIsMoved() async throws {
        // y.bin is damaged (a repair would move it aside first); x.bin is a link to nothing.
        // The refusal is known before the run starts, so nothing is moved or created.
        let staged = try await stage("refuse-first", members: ["x.bin", "y.bin"])
        defer { try? FileManager.default.removeItem(at: staged.root) }
        let x = staged.folder.appendingPathComponent("x.bin")
        try FileManager.default.removeItem(at: x)
        try link(x, to: "data/nothing.bin")
        _ = try damage(staged.folder.appendingPathComponent("y.bin"))
        let before = try contents(staged.folder)

        let run = Run()
        #expect(await shim(anchor: staged.par, repair: true, run: run) == PAR2SHIM_LOGIC_ERROR)
        #expect(
            run.lines.contains {
                $0.contains("\"x.bin\", which cannot be used") && $0.contains("does not exist")
            })
        #expect(try contents(staged.folder) == before)
    }

    @Test func aCreateThatFailsAfterFilesWereMovedLeavesNoEmptyFiles() async throws {
        // Five missing members; after the checks, `sub` (where one of them goes) becomes a link
        // out of the folder, so creating that one is refused. The empty files made for the
        // members created before it are removed, not left standing in for them.
        let root = try scratch("placeholders")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("set")
        let outside = root.appendingPathComponent("outside")
        let sub = folder.appendingPathComponent("sub")
        for dir in [sub, outside] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        // Fixed contents, so the engine's order of the members is the same on every run.
        let names = ["a.bin", "m1.bin", "m2.bin", "m3.bin", "m4.bin", "sub/x.bin"]
        var files: [URL] = []
        for (index, name) in names.enumerated() {
            let url = folder.appendingPathComponent(name)
            try Data(repeating: UInt8(index + 1), count: 8192).write(to: url)
            files.append(url)
        }
        let par = folder.appendingPathComponent("set.par2")
        try await Par2Create.createSet(
            parFile: par, files: files, blockSize: 4096, recoveryBlockCount: 20)
        for name in names.dropFirst() {
            try FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
        let run = Run(onLine: { line in
            guard Self.isLastLineBeforeRepair(line) else { return }
            try? FileManager.default.removeItem(at: sub)
            try? FileManager.default.createSymbolicLink(at: sub, withDestinationURL: outside)
        })

        #expect(await shim(anchor: par, repair: true, run: run) != PAR2SHIM_SUCCESS)
        #expect(try contents(outside).isEmpty)
        #expect(try contents(folder).filter { !$0.hasPrefix("set.") } == ["a.bin", "sub"])
    }
}

/// A member whose name this volume cannot hold — longer than 255 characters, or bytes that are
/// not text it takes — reads as missing, as a plain path lookup would answer, and a repair
/// that would have to make it stops before it moves anything.
struct EngineUnholdableNameTests {

    enum Name: String, CaseIterable, Sendable {
        case tooLong, latin1

        var bytes: Data {
            switch self {
            case .tooLong: Data(String(repeating: "漢", count: 256).utf8)
            case .latin1: Data([0x63, 0x61, 0x66, 0xE9, 0x2E, 0x62, 0x69, 0x6E])  // "café.bin"
            }
        }
    }

    private func random(_ count: Int) -> Data {
        Data((0..<count).map { _ in UInt8.random(in: .min ... .max) })
    }

    /// A set over a.bin, x.bin and y.bin whose description names x.bin `name` instead, with
    /// x.bin still there (so its data is found under its old name) and y.bin damaged.
    private func stage(_ name: Name) async throws -> (dir: URL, par: URL, damaged: Data) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("unholdable-\(name.rawValue)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var files: [URL] = []
        for (file, size) in [("a.bin", 40_000), ("x.bin", 20_000), ("y.bin", 20_000)] {
            let url = dir.appendingPathComponent(file)
            try random(size).write(to: url)
            files.append(url)
        }
        let par = dir.appendingPathComponent("set.par2")
        try await Par2Create.createSet(
            parFile: par, files: files, blockSize: 4096, recoveryBlockCount: 20)
        try Par2Surgery.rewrite(folder: dir) { packet in
            guard packet.type == Par2Surgery.fileDescType,
                Par2Surgery.fileDesc(packet.body).name == "x.bin"
            else { return [packet] }
            var body = packet.body.prefix(56)
            body.append(name.bytes)
            return [Par2Surgery.Packet(type: packet.type, body: Data(body))]
        }
        let y = dir.appendingPathComponent("y.bin")
        var damaged = try Data(contentsOf: y)
        damaged.replaceSubrange(0..<4096, with: Data(count: 4096))
        try damaged.write(to: y)
        return (dir, par, damaged)
    }

    private func names(_ dir: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
    }

    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []
        func append(_ line: String) {
            lock.lock()
            storage.append(line)
            lock.unlock()
        }
        var all: [String] {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    private func shim(_ par: URL, extra: URL, repair: Bool) async -> (Par2ShimResult, [String]) {
        let lines = Lines()
        let result = await withCheckedContinuation {
            (done: CheckedContinuation<Par2ShimResult, Never>) in
            Thread {
                let context = Unmanaged.passUnretained(lines).toOpaque()
                let path = strdup(extra.path)
                defer { free(path) }
                var extras: [UnsafePointer<CChar>?] = [UnsafePointer(path)]
                let result = extras.withUnsafeMutableBufferPointer { buffer in
                    par2shim_repair_vetted(
                        par.path, nil, buffer.baseAddress, 1, 0, 0, repair ? 1 : 0,
                        { context, line, _ in
                            guard let context, let line else { return }
                            Unmanaged<Lines>.fromOpaque(context).takeUnretainedValue()
                                .append(String(cString: line))
                        }, context, nil, nil, nil, nil)
                }
                done.resume(returning: result)
            }.start()
        }
        return (result, lines.all)
    }

    @Test(arguments: Name.allCases)
    func aVerifyCallsItMissingAndFindsItsDataUnderAnotherName(name: Name) async throws {
        let staged = try await stage(name)
        defer { try? FileManager.default.removeItem(at: staged.dir) }
        let (result, lines) = await shim(
            staged.par, extra: staged.dir.appendingPathComponent("x.bin"), repair: false)

        #expect(result == PAR2SHIM_REPAIR_POSSIBLE, "\(lines)")
        #expect(lines.contains { $0.hasPrefix("Target: \"") && $0.hasSuffix("\" - missing.") })
        #expect(lines.contains { $0.hasPrefix("File: \"x.bin\" - is a match for") })
        #expect(!lines.contains { $0.contains("cannot be used") })
    }

    @Test(arguments: Name.allCases)
    func aRepairThatWouldHaveToMakeItChangesNothing(name: Name) async throws {
        let staged = try await stage(name)
        defer { try? FileManager.default.removeItem(at: staged.dir) }
        let before = try names(staged.dir)
        let (result, lines) = await shim(
            staged.par, extra: staged.dir.appendingPathComponent("x.bin"), repair: true)

        #expect(result == PAR2SHIM_FILE_IO_ERROR, "\(lines)")
        #expect(
            lines.contains {
                $0.contains(
                    "which cannot be made in the set's folder: this volume cannot hold its name")
            })
        // Nothing moved aside, renamed or made: the damaged y.bin is still there as it was.
        #expect(try names(staged.dir) == before)
        #expect(try Data(contentsOf: staged.dir.appendingPathComponent("y.bin")) == staged.damaged)
    }

    @Test(.enabled(if: getuid() != 0, "root reads a file whatever its mode"))
    func aRepairThatFindsAFileItCannotReadUnderAMissingMembersNameChangesNothing() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("unreadable-member-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            chmod(dir.appendingPathComponent("y.bin").path, 0o644)
            try? FileManager.default.removeItem(at: dir)
        }
        var files: [URL] = []
        for (file, size) in [("a.bin", 40_000), ("x.bin", 20_000), ("y.bin", 20_000)] {
            let url = dir.appendingPathComponent(file)
            try random(size).write(to: url)
            files.append(url)
        }
        let par = dir.appendingPathComponent("set.par2")
        try await Par2Create.createSet(
            parFile: par, files: files, blockSize: 4096, recoveryBlockCount: 20)
        let x = dir.appendingPathComponent("x.bin")
        var damaged = try Data(contentsOf: x)
        damaged.replaceSubrange(0..<4096, with: Data(count: 4096))
        try damaged.write(to: x)
        // y.bin is there but cannot be read, so the run counts it missing; making it again
        // would fail on the name, so the repair must stop before x.bin is moved aside.
        #expect(chmod(dir.appendingPathComponent("y.bin").path, 0) == 0)
        let before = try names(dir)

        let (result, lines) = await shim(
            par, extra: dir.appendingPathComponent("a.bin"), repair: true)

        #expect(result == PAR2SHIM_FILE_IO_ERROR, "\(lines)")
        #expect(lines.contains("Target: \"y.bin\" - missing."), "\(lines)")
        #expect(
            lines.contains {
                $0.contains(
                    "\"y.bin\", which cannot be made in the set's folder: a file is already there "
                        + "under its name that cannot be read (Permission denied)")
            }, "\(lines)")
        #expect(try names(dir) == before)
        #expect(try Data(contentsOf: x) == damaged)
    }

    @Test func throughTheAppAVerifyShowsItMissingAndARepairSaysWhy() async throws {
        let staged = try await stage(.tooLong)
        defer { try? FileManager.default.removeItem(at: staged.dir) }
        try FileManager.default.removeItem(at: staged.dir.appendingPathComponent("x.bin"))

        func run(repair: Bool) async throws -> [EngineEvent] {
            let route = SessionRoute(
                mode: .verifyRepair, folderBookmark: try? ScopedAccess.bookmark(for: staged.dir),
                anchorBookmark: try ScopedAccess.bookmark(for: staged.par), autoRepair: repair)
            var events: [EngineEvent] = []
            for await event in EmbeddedEngine(repairsAutomatically: repair).run(route) {
                events.append(event)
            }
            return events
        }

        let verify = try await run(repair: false)
        #expect(
            verify.contains {
                if case .docStatusChanged(.repairNeeded) = $0 { true } else { false }
            })
        #expect(
            verify.contains {
                if case .fileStatusChanged(_, .recoverableMissing) = $0 { true } else { false }
            })

        let before = try names(staged.dir)
        let repair = try await run(repair: true)
        guard case .finished(.failure(.engine(_, let message)))? = repair.last else {
            Issue.record("expected an engine failure, got \(String(describing: repair.last))")
            return
        }
        #expect(message.contains("cannot hold its name (File name too long)"))
        #expect(try names(staged.dir) == before)
    }
}
