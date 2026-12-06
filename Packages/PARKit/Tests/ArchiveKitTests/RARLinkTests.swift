import CUnrar
import Foundation
import ModernPARCore
import Testing

@testable import ArchiveKit

/// RAR symlink entries that cannot take their own name. A later link whose name an earlier
/// entry uses is kept beside it under a number; a link whose name leads to no place of its own
/// is not made at all, and reads as skipped (the run partial, the volumes kept), never as
/// extracted. Nothing is ever written through a link.
struct RARLinkTests {

    static let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/rar")

    private func extract(
        _ archive: String, conflicts: ConflictPolicy = .cancel,
        prepare: (URL) throws -> Void = { _ in }
    ) async throws -> (events: [EngineEvent], folder: URL) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("rar-links-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try prepare(folder)
        let anchor = folder.appendingPathComponent(archive)
        try FileManager.default.copyItem(
            at: Self.fixtures.appendingPathComponent(archive), to: anchor)
        let route = SessionRoute(
            mode: .extractArchive,
            folderBookmark: try? ScopedAccess.bookmark(for: folder),
            anchorBookmark: try ScopedAccess.bookmark(for: anchor))
        let stream = RARExtractor(trash: .unavailable, nameRules: { _ in .caseBlind }).extract(
            route, options: ExtractOptions(segmentDisposal: .deletePermanently),
            password: CountingPasswordProvider(nil), conflicts: AutoConflictResolver(conflicts))
        var events: [EngineEvent] = []
        for await event in stream { events.append(event) }
        return (events, folder)
    }

    private func rowStatuses(_ events: [EngineEvent]) -> [FileStatus] {
        var rows: [FileEntry] = []
        var last: [UUID: FileStatus] = [:]
        for event in events {
            switch event {
            case .filesDiscovered(let found): rows += found
            case .fileStatusChanged(let id, let status): last[id] = status
            default: break
            }
        }
        return rows.map { last[$0.id] ?? $0.status }
    }

    private func logLines(_ events: [EngineEvent]) -> [String] {
        events.compactMap { if case .logLine(let line) = $0 { line } else { nil } }
    }

    /// A file of the user's beside the archive, with a known mode and times.
    private func plantVictim(_ url: URL) throws -> stat {
        try "mine\n".write(to: url, atomically: false, encoding: .utf8)
        chmod(url.path, 0o644)
        var times = [
            timespec(tv_sec: 1_000_000_000, tv_nsec: 0),
            timespec(tv_sec: 1_000_000_000, tv_nsec: 0),
        ]
        utimensat(AT_FDCWD, url.path, &times, 0)
        var info = stat()
        lstat(url.path, &info)
        return info
    }

    /// Nothing about the user's file changed: not its content, mode, modification time or
    /// status-change time (which any chmod or utimes moves).
    private func expectUntouched(_ url: URL, since before: stat) throws {
        var info = stat()
        #expect(lstat(url.path, &info) == 0)
        #expect(info.st_mode == before.st_mode, "mode \(String(info.st_mode, radix: 8))")
        #expect(info.st_mtimespec.tv_sec == 1_000_000_000)
        #expect(info.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec)
        #expect(info.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec)
        #expect(try String(contentsOf: url, encoding: .utf8) == "mine\n")
    }

    private func linkTarget(_ url: URL) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)
    }

    @Test func linksThatShareANameAreKeptSideBySide() async throws {
        let (events, folder) = try await extract("link-twins.rar")
        defer { try? FileManager.default.removeItem(at: folder) }
        guard case .finished(.success(let summary)) = events.last else {
            Issue.record("did not succeed: \(events.suffix(3))")
            return
        }
        #expect(summary.payloadFullyDelivered)
        let out = folder.appendingPathComponent("link-twins")
        #expect(
            try String(contentsOf: out.appendingPathComponent("same"), encoding: .utf8)
                == "a file\n")
        #expect(linkTarget(out.appendingPathComponent("SAME 2")) == "target.txt")
        #expect(linkTarget(out.appendingPathComponent("link")) == "target.txt")
        #expect(linkTarget(out.appendingPathComponent("link 2")) == "target.txt")
        #expect(rowStatuses(events) == [.ok, .ok, .ok, .ok, .ok])
    }

    @Test func aLinkThatCannotBeMadeReadsAsSkipped() async throws {
        let (events, folder) = try await extract("dot-links.rar")
        defer { try? FileManager.default.removeItem(at: folder) }
        guard case .finished(.success(let summary)) = events.last else {
            Issue.record("did not succeed: \(events.suffix(3))")
            return
        }
        #expect(!summary.payloadFullyDelivered)
        // "." and "d/.." name no place of their own; "d/." is the folder "d", so that link is
        // saved beside it.
        #expect(rowStatuses(events) == [.ok, .notInSet, .notInSet, .ok, .ok])
        #expect(
            linkTarget(folder.appendingPathComponent("dot-links/d 2")) == "target.txt")
        let lines = events.compactMap { if case .logLine(let line) = $0 { line } else { nil } }
        #expect(
            lines.contains("Skipped \"d/..\" (its name leads to no place inside the destination)."))
        // A partial run keeps the archive, even with permanent deletion chosen.
        #expect(
            FileManager.default.fileExists(
                atPath: folder.appendingPathComponent("dot-links.rar").path))
        let out = folder.appendingPathComponent("dot-links")
        #expect(
            FileManager.default.fileExists(atPath: out.appendingPathComponent("after.txt").path))
    }

    /// Nothing is planned beneath a link's name: an entry there is withheld, and so is a link
    /// whose target is the top of the output.
    @Test func nothingIsWrittenThroughALink() async throws {
        let (events, folder) = try await extract("link-paths.rar")
        defer { try? FileManager.default.removeItem(at: folder) }
        guard case .finished(.success(let summary)) = events.last else {
            Issue.record("did not succeed: \(events.suffix(3))")
            return
        }
        #expect(!summary.payloadFullyDelivered)
        #expect(rowStatuses(events) == [.notInSet, .notInSet, .ok])
        let lines = logLines(events)
        #expect(lines.contains("Skipped \"lnk/f.txt\" (its path leads through a link)."))
        #expect(
            lines.contains("Skipped \"lnk\" (a link whose target is outside the destination)."))
        // One item is left, so it is placed as it is, beside the archive (which is kept).
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
                == ["after.txt", "link-paths.rar"])
    }

    /// Links that each point up, with a file beneath both: none is made, and nothing lands
    /// anywhere.
    @Test func aChainOfLinksCannotLeadOutOfTheOutput() async throws {
        let (events, folder) = try await extract("link-chain.rar")
        defer { try? FileManager.default.removeItem(at: folder) }
        guard case .finished(.success(let summary)) = events.last else {
            Issue.record("did not succeed: \(events.suffix(3))")
            return
        }
        #expect(!summary.payloadFullyDelivered)
        #expect(rowStatuses(events) == [.notInSet, .notInSet, .notInSet])
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        #expect(names == ["link-chain.rar"], "got \(names)")
    }

    /// A symlink that also carries the directory flag is one item, never a folder: nothing is
    /// written beneath its name, so a chain of links cannot carry a file beside the archive.
    /// The same holds for the RAR 1.5–4.x form, whose link targets are checked once written.
    @Test(arguments: ["dir-link-escape.rar", "rar3-dir-link-escape.rar"])
    func aLinkMarkedAsAFolderNeverCarriesAnEntryOutOfTheOutput(_ archive: String) async throws {
        var victim = stat()
        let (events, folder) = try await extract(archive) { folder in
            victim = try plantVictim(folder.appendingPathComponent("victim.txt"))
        }
        defer { try? FileManager.default.removeItem(at: folder) }
        guard case .finished(.success(let summary)) = events.last else {
            Issue.record("did not succeed: \(events.suffix(3))")
            return
        }
        #expect(!summary.payloadFullyDelivered)
        try expectUntouched(folder.appendingPathComponent("victim.txt"), since: victim)
        #expect(rowStatuses(events) == [.notInSet, .notInSet, .notInSet, .ok])
        let lines = logLines(events)
        #expect(lines.contains("Skipped \"d/l2/victim.txt\" (its path leads through a link)."))
        #expect(
            lines.contains(
                "Skipped \"d/e/f/l1\" (a link whose target is outside the destination)."))
        #expect(
            lines.contains(
                "Skipped \"d/l2\" (a link whose target leads through another link)."))
        // No link is left anywhere in the output.
        let base = folder.path
        for path in FileManager.default.subpaths(atPath: base) ?? [] {
            #expect(
                (try? FileManager.default.destinationOfSymbolicLink(atPath: base + "/" + path))
                    == nil, "\(path) is a link")
        }
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(archive).path))
    }

    /// A `/` followed by a combining mark divides a name like any other `/`: a folder entry
    /// whose name, read that way, is a link's name is never made, so nothing reaches the
    /// user's file beside the archive through the link (RAR 1.5–4.x, folder mode 0000 and
    /// 0777).
    @Test(arguments: ["rar3-combining-link.rar", "rar3-combining-link-open.rar"])
    func aSlashBeforeACombiningMarkNeverLeadsAFolderThroughALink(_ archive: String)
        async throws
    {
        var victim = stat()
        let (events, folder) = try await extract(archive) { folder in
            victim = try plantVictim(folder.appendingPathComponent("victim"))
        }
        defer {
            for path in FileManager.default.subpaths(atPath: folder.path) ?? [] {
                chmod(folder.path + "/" + path, 0o755)
            }
            try? FileManager.default.removeItem(at: folder)
        }
        try expectUntouched(folder.appendingPathComponent("victim"), since: victim)
        guard case .finished(.success(let summary)) = events.last else {
            Issue.record("did not succeed: \(events.suffix(3))")
            return
        }
        #expect(!summary.payloadFullyDelivered)
        #expect(
            logLines(events).contains(
                "Skipped \"d/./\u{301}v\" (its path leads through a link)."))
        let out = folder.appendingPathComponent(String(archive.dropLast(4)))
        #expect(
            try String(contentsOf: out.appendingPathComponent("after.txt"), encoding: .utf8)
                == "a\n")
        // Neither link is left: one leads to the top of the output, the other through it.
        for path in FileManager.default.subpaths(atPath: folder.path) ?? [] {
            #expect(linkTarget(folder.appendingPathComponent(path)) == nil, "\(path) is a link")
        }
    }

    /// `d/\u{301}x` and `d/./\u{301}x` are one place on disk: the later is saved beside
    /// the earlier, and a symlink `d/\u{301}l` is read from the folder `d`.
    @Test func aSlashBeforeACombiningMarkKeepsTwinsApart() async throws {
        let (events, folder) = try await extract("combining-slash.rar")
        defer { try? FileManager.default.removeItem(at: folder) }
        guard case .finished(.success(let summary)) = events.last else {
            Issue.record("did not succeed: \(events.suffix(3))")
            return
        }
        #expect(!summary.payloadFullyDelivered)
        let d = folder.appendingPathComponent("combining-slash/d")
        #expect(
            try String(contentsOf: d.appendingPathComponent("\u{301}x"), encoding: .utf8)
                == "first\n")
        #expect(
            try String(contentsOf: d.appendingPathComponent("\u{301}x 2"), encoding: .utf8)
                == "second\n")
        #expect(linkTarget(d.appendingPathComponent("\u{301}l")) == nil)
        #expect(
            logLines(events).contains(
                "Skipped \"d/\u{301}l\" (a link whose target is not an entry of this archive)."))
    }

    /// A link whose target the engine reads further than it hands it over (an overlong NUL
    /// inside it) is never made: the plan cannot know where it leads.
    @Test func aLinkTargetThatDoesNotReadBackWholeIsWithheld() async throws {
        let (events, folder) = try await extract("link-nul.rar")
        defer { try? FileManager.default.removeItem(at: folder) }
        guard case .finished(.success(let summary)) = events.last else {
            Issue.record("did not succeed: \(events.suffix(3))")
            return
        }
        #expect(!summary.payloadFullyDelivered)
        let out = folder.appendingPathComponent("link-nul")
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: out.path).sorted()
                == ["after.txt", "x", "y"])
        var info = stat()
        #expect(lstat(out.appendingPathComponent("y").path, &info) == 0)
        #expect(info.st_mode & 0o7777 == 0o600)
        #expect(info.st_nlink == 1)
        let lines = logLines(events)
        for name in ["hard", "copy", "soft"] {
            #expect(
                lines.contains("Skipped \"\(name)\" (a link whose target cannot be read whole)."),
                "\(lines)")
        }
        #expect(rowStatuses(events) == [.ok, .ok, .notInSet, .notInSet, .notInSet, .ok])
    }

    /// A symlink whose target climbs to the top of the output and comes back down names the
    /// top-level item by its archive name, which the output may not keep: placed as "d 2"
    /// beside the user's own `d`, it would lead into the user's folder. Such a link is not
    /// made; one that stays inside its top-level item is.
    @Test func aSymlinkThroughTheTopOfTheOutputIsNotMade() async throws {
        let (events, folder) = try await extract("link-through-top.rar", conflicts: .keepBoth) {
            folder in
            let own = folder.appendingPathComponent("d")
            try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
            try "mine\n".write(
                to: own.appendingPathComponent("x"), atomically: false, encoding: .utf8)
        }
        defer { try? FileManager.default.removeItem(at: folder) }
        guard case .finished(.success(let summary)) = events.last else {
            Issue.record("did not succeed: \(events.suffix(3))")
            return
        }
        #expect(!summary.payloadFullyDelivered)
        let out = folder.appendingPathComponent("d 2")
        #expect(
            try String(contentsOf: out.appendingPathComponent("x"), encoding: .utf8) == "inner\n")
        #expect(linkTarget(out.appendingPathComponent("sub/ok")) == "../x")
        #expect(linkTarget(out.appendingPathComponent("sub/l")) == nil)
        #expect(linkTarget(out.appendingPathComponent("m")) == nil)
        let lines = logLines(events)
        for name in ["d/sub/l", "d/m"] {
            #expect(
                lines.contains(
                    "Skipped \"\(name)\" (a link whose target leads through the top of the output)."
                ), "\(lines)")
        }
        #expect(
            try String(contentsOf: folder.appendingPathComponent("d/x"), encoding: .utf8)
                == "mine\n")
    }

    /// The same inside the output: an entry beneath a link marked as a folder never lands on
    /// the earlier entry the link points at.
    @Test func aLinkMarkedAsAFolderNeverCarriesAnEntryOntoAnother() async throws {
        let (events, folder) = try await extract("dir-link-inside.rar")
        defer { try? FileManager.default.removeItem(at: folder) }
        guard case .finished(.success(let summary)) = events.last else {
            Issue.record("did not succeed: \(events.suffix(3))")
            return
        }
        #expect(!summary.payloadFullyDelivered)
        let out = folder.appendingPathComponent("dir-link-inside")
        #expect(
            try String(contentsOf: out.appendingPathComponent("sub/x"), encoding: .utf8)
                == "first x\n")
        #expect(linkTarget(out.appendingPathComponent("a")) == "sub")
        #expect(rowStatuses(events) == [.ok, .ok, .notInSet])
    }

    /// UnRAR reads `\` in a hard link's or copy's target as `/`, and turns a Windows link's
    /// `\` into `/` (dropping a leading `\??\`): such a target that reaches a renamed twin
    /// is not made either.
    @Test func aLinkTargetWithBackslashesIsReadTheWayTheEngineReadsIt() async throws {
        let (events, folder) = try await extract("link-backslash.rar")
        defer { try? FileManager.default.removeItem(at: folder) }
        guard case .finished(.success(let summary)) = events.last else {
            Issue.record("did not succeed: \(events.suffix(3))")
            return
        }
        #expect(!summary.payloadFullyDelivered)
        let out = folder.appendingPathComponent("link-backslash")
        for name in ["hard", "copy", "win", "win-abs", "junction"] {
            #expect(
                (try? FileManager.default.attributesOfItem(
                    atPath: out.appendingPathComponent(name).path)) == nil, "\(name) was made")
        }
        #expect(
            try String(contentsOf: out.appendingPathComponent("hard-ok"), encoding: .utf8)
                == "first a\n")
        #expect(
            rowStatuses(events) == [
                .ok, .ok, .notInSet, .notInSet, .notInSet, .notInSet, .notInSet, .ok,
            ])
    }

    /// Folders whose names differ only in letter case or Unicode form are one folder on this
    /// disk; a link reaches a file there only by the full name the archive gives that file.
    @Test func aLinkIntoTwinFoldersReachesOnlyTheEntryItNames() async throws {
        let (events, folder) = try await extract("twin-folders.rar")
        defer { try? FileManager.default.removeItem(at: folder) }
        guard case .finished(.success(let summary)) = events.last else {
            Issue.record("did not succeed: \(events.suffix(3))")
            return
        }
        #expect(!summary.payloadFullyDelivered)
        let out = folder.appendingPathComponent("twin-folders")
        for name in ["hard", "copy", "soft", "hard-nfd"] {
            #expect(
                (try? FileManager.default.attributesOfItem(
                    atPath: out.appendingPathComponent(name).path)) == nil, "\(name) was made")
        }
        #expect(
            try String(contentsOf: out.appendingPathComponent("hard-ok"), encoding: .utf8)
                == "first a\n")
        #expect(
            rowStatuses(events) == [
                .ok, .ok, .notInSet, .notInSet, .notInSet, .ok, .ok, .notInSet, .ok,
            ])
    }

    /// A target that leads through another link is never followed: not to a twin, and not
    /// out of the output to a file beside the archive, which is neither linked nor copied
    /// nor changed.
    @Test func aLinkWhoseTargetLeadsThroughAnotherLinkIsNotMade() async throws {
        let (events, folder) = try await extract("link-through-link.rar")
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(rowStatuses(events) == [.ok, .ok, .ok, .notInSet, .notInSet, .notInSet])
        let out = folder.appendingPathComponent("link-through-link")
        #expect(linkTarget(out.appendingPathComponent("s")) == "t")
        for name in ["hard", "copy", "soft"] {
            #expect(
                (try? FileManager.default.attributesOfItem(
                    atPath: out.appendingPathComponent(name).path)) == nil, "\(name) was made")
        }

        let mine = "somefile"
        let (outside, other) = try await extract("link-escape-target.rar") { folder in
            let file = folder.appendingPathComponent(mine)
            try "user data\n".write(to: file, atomically: false, encoding: .utf8)
            chmod(file.path, 0o400)
        }
        defer { try? FileManager.default.removeItem(at: other) }
        var info = stat()
        #expect(lstat(other.appendingPathComponent(mine).path, &info) == 0)
        #expect(info.st_mode & 0o7777 == 0o400)
        #expect(info.st_nlink == 1)
        #expect(rowStatuses(outside) == [.notInSet, .notInSet, .notInSet, .notInSet, .ok])
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: other.path).sorted()
                == ["after.txt", "link-escape-target.rar", mine])
        chmod(other.appendingPathComponent(mine).path, 0o600)
    }

    /// The engine itself never writes through a link it meets in the staging folder: with an
    /// entry redirected beneath a symlink there, the link is replaced by a real folder and the
    /// folder it pointed at is left alone (UnRAR's own check, kept on for redirected entries).
    @Test func theEngineNeverWritesThroughALinkInStaging() throws {
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("rar-engine-links-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: staging.appendingPathComponent("sub"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileManager.default.createSymbolicLink(
            atPath: staging.appendingPathComponent("a").path, withDestinationPath: "sub")
        let (stream, continuation) = AsyncStream<EngineEvent>.makeStream()
        let token = ExtractCancelToken()
        // dir-link-inside.rar: "sub/x", the link "a", then "a/x"; the link is withheld, so the
        // symlink planted above is the one "a/x" meets.
        let bridge = ExtractBridge(
            continuation: continuation, idsByName: [:], legacyEncryptedNames: [],
            totalBytes: 0,
            broker: PasswordBroker(
                provider: CountingPasswordProvider(nil), token: token, archiveName: "a"),
            token: token,
            overridePathsByIndex: [
                0: staging.appendingPathComponent("sub/x").path,
                2: staging.appendingPathComponent("a/x").path,
            ])
        let result = RARExtractor.extractArchive(
            at: Self.fixtures.appendingPathComponent("dir-link-inside.rar"), into: staging,
            keepBroken: false, bridge: bridge)
        continuation.finish()
        _ = stream
        #expect(result == UNRARSHIM_SUCCESS)
        #expect(
            try String(contentsOf: staging.appendingPathComponent("sub/x"), encoding: .utf8)
                == "first x\n")
        #expect(StagingCheck.mode(of: "a", under: staging.path) == S_IFDIR)
        #expect(
            try String(contentsOf: staging.appendingPathComponent("a/x"), encoding: .utf8)
                == "second x\n")
    }

    /// The staging check looks at each part of a path itself: a link on the way is never
    /// followed.
    @Test func theStagingCheckNeverLooksThroughALink() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("staging-check-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("d"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "x".write(to: root.appendingPathComponent("d/f"), atomically: false, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("l").path, withDestinationPath: "d")
        #expect(StagingCheck.mode(of: "d/f", under: root.path) == S_IFREG)
        #expect(StagingCheck.mode(of: "d", under: root.path) == S_IFDIR)
        #expect(StagingCheck.mode(of: "l", under: root.path) == S_IFLNK)
        #expect(StagingCheck.mode(of: "l/f", under: root.path) == nil)
        #expect(StagingCheck.mode(of: "d/f/g", under: root.path) == nil)
        #expect(StagingCheck.mode(of: "d/../d/f", under: root.path) == nil)
        #expect(StagingCheck.mode(of: "f", under: root.appendingPathComponent("l").path) == nil)
    }

    /// Before anything is placed, a delivered entry that is not at its planned place, or not
    /// of its own kind, stops the run; a written symlink whose text leads nowhere it may is
    /// removed and reads as skipped.
    @Test func theStagingFolderIsCheckedBeforeAnythingIsPlaced() throws {
        let staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("staging-plan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let entries = [
            RAREntry(
                name: "a", unpackedSize: 1, isDirectory: false, isEncrypted: false, unpVersion: 50),
            RAREntry(
                name: "s", unpackedSize: 0, isDirectory: false, isEncrypted: false, unpVersion: 29,
                redirectKind: 1),
        ]
        let plan = RAROutputPlan.plan(
            entries.map {
                .init(
                    path: $0.name, isDirectory: $0.isDirectory,
                    link: .init(kind: $0.redirectKind, target: $0.redirectTarget))
            })
        func bridge() -> ExtractBridge {
            let (_, continuation) = AsyncStream<EngineEvent>.makeStream()
            let token = ExtractCancelToken()
            let bridge = ExtractBridge(
                continuation: continuation, idsByName: [:], legacyEncryptedNames: [],
                totalBytes: 0,
                broker: PasswordBroker(
                    provider: CountingPasswordProvider(nil), token: token, archiveName: "a"),
                token: token)
            bridge.fileDone("a", code: 0, index: 0)
            bridge.fileDone("s", code: 0, index: 1)
            return bridge
        }
        let a = staging.appendingPathComponent("a")
        let s = staging.appendingPathComponent("s")
        // "a" is a folder, not the file it should be.
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: s.path, withDestinationPath: "a")
        #expect(
            RARExtractor.checkStaging(staging, entries: entries, plan: plan, bridge: bridge())
                != nil)
        // As planned: the link to "a" stays.
        try FileManager.default.removeItem(at: a)
        try "a".write(to: a, atomically: false, encoding: .utf8)
        var checked = bridge()
        #expect(
            RARExtractor.checkStaging(staging, entries: entries, plan: plan, bridge: checked) == nil
        )
        #expect(checked.skipped == 0)
        #expect(linkTarget(s) == "a")
        // A link that leads out of the staging folder is removed.
        try FileManager.default.removeItem(at: s)
        try FileManager.default.createSymbolicLink(atPath: s.path, withDestinationPath: "../a")
        checked = bridge()
        #expect(
            RARExtractor.checkStaging(staging, entries: entries, plan: plan, bridge: checked) == nil
        )
        #expect(checked.skipped == 1)
        #expect(checked.deliveredEntries == [0])
        #expect((try? FileManager.default.attributesOfItem(atPath: s.path)) == nil)
    }

    @Test func aLinkIsMadeOnlyWhenItsTargetReachesTheEntryItNames() async throws {
        let (events, folder) = try await extract("link-to-twin.rar")
        defer { try? FileManager.default.removeItem(at: folder) }
        guard case .finished(.success(let summary)) = events.last else {
            Issue.record("did not succeed: \(events.suffix(3))")
            return
        }
        #expect(!summary.payloadFullyDelivered)
        let out = folder.appendingPathComponent("link-to-twin")
        func text(_ name: String) -> String? {
            try? String(contentsOf: out.appendingPathComponent(name), encoding: .utf8)
        }
        #expect(text("README 2.txt") == "second readme\n")
        for name in ["hard", "copy", "soft"] {
            #expect(
                (try? FileManager.default.attributesOfItem(
                    atPath: out.appendingPathComponent(name).path)) == nil, "\(name) was made")
        }
        #expect(text("hard-ok") == "first readme\n")
        #expect(text("copy-ok") == "first readme\n")
        #expect(linkTarget(out.appendingPathComponent("soft-ok")) == "Readme.txt")
        #expect(
            rowStatuses(events) == [.ok, .ok, .notInSet, .notInSet, .notInSet, .ok, .ok, .ok])
        let lines = events.compactMap { if case .logLine(let line) = $0 { line } else { nil } }
        #expect(
            lines.contains(
                "Skipped \"hard\" (a link whose target shares its name with another entry on this disk)."
            ))
        #expect(
            FileManager.default.fileExists(
                atPath: folder.appendingPathComponent("link-to-twin.rar").path))
    }

    @Test func thePlanChecksWhereALinksTargetLands() {
        func withheld(_ entries: [RAROutputPlan.Entry]) -> Set<Int> {
            Set(RAROutputPlan.plan(entries).withheld.keys)
        }
        func file(_ path: String) -> RAROutputPlan.Entry { .init(path: path, isDirectory: false) }
        func link(_ path: String, _ kind: RAROutputPlan.Link.Kind, _ target: String?)
            -> RAROutputPlan.Entry
        {
            .init(path: path, isDirectory: false, link: .init(kind, target: target))
        }
        func dirLink(_ path: String, _ target: String) -> RAROutputPlan.Entry {
            .init(path: path, isDirectory: true, link: .init(.symlink, target: target))
        }
        // Up to the top and back down into the link's own top-level item: withheld, since
        // that item may be placed under another name. Into another top-level item: made.
        #expect(withheld([file("d/x"), link("d/sub/l", .symlink, "../../d/x")]) == [1])
        #expect(withheld([file("d/x"), link("d/sub/l", .symlink, "../../D/x")]) == [1])
        #expect(withheld([file("d/x"), link("d/l", .symlink, "../d/sub/../x")]) == [1])
        #expect(withheld([file("d/x"), link("d/sub/l", .symlink, "../x")]).isEmpty)
        #expect(withheld([file("e/x"), link("d/l", .symlink, "../e/x")]).isEmpty)
        #expect(
            withheld([file("e/x"), link("d/l", .symlink, "../e/../d/l2"), file("d/l2")]) == [1])
        // A symlink resolves from its own folder, through folders by name.
        #expect(withheld([file("d/a"), file("d/A"), link("d/s", .symlink, "A")]) == [2])
        #expect(withheld([file("d/a"), file("d/A"), link("d/s", .symlink, "a")]).isEmpty)
        #expect(withheld([file("d/a"), file("d/A"), link("e/s", .symlink, "../d/A")]) == [2])
        // Through a folder that was renamed away from the name.
        #expect(
            withheld([file("n"), file("N/in"), link("s", .symlink, "N/in")]) == [2])
        #expect(withheld([file("n"), file("N/in"), link("N/s", .symlink, "in")]).isEmpty)
        // Twin folders are one folder: only the full name an entry has reaches it.
        #expect(withheld([file("D/x"), file("d/y"), link("s", .symlink, "D/y")]) == [2])
        #expect(withheld([file("D/x"), file("d/y"), link("s", .symlink, "d/y")]).isEmpty)
        // A folder reached by a symlink must have that one spelling.
        #expect(withheld([file("D/x"), link("s", .symlink, "D")]).isEmpty)
        #expect(withheld([file("D/x"), file("d/y"), link("s", .symlink, "D")]) == [2])
        // Nothing of the archive's there, outside the destination, or the top itself.
        #expect(withheld([file("a"), link("s", .symlink, "zz")]) == [1])
        #expect(withheld([file("a"), link("s", .symlink, "/etc/a")]) == [1])
        #expect(withheld([file("a"), link("s", .symlink, "../../a")]) == [1])
        #expect(withheld([file("a"), link("s", .symlink, ".")]) == [1])
        // Hard links and copies give an archive name, read with `\` as `/`, of an entry
        // already written.
        #expect(withheld([file("a"), file("A"), link("h", .hardLink, "A")]) == [2])
        #expect(withheld([file("a"), file("A"), link("h", .hardLink, "./a")]).isEmpty)
        #expect(withheld([file("a"), link("h", .hardLink, "..")]) == [1])
        #expect(withheld([file("d/a"), file("d/A"), link("h", .fileCopy, "d\\A")]) == [2])
        #expect(withheld([file("d/a"), file("d/A"), link("h", .fileCopy, "d\\a")]).isEmpty)
        #expect(withheld([link("h", .hardLink, "a"), file("a")]) == [0])
        #expect(withheld([file("a"), link("h", .hardLink, nil)]) == [1])
        // A Windows link's `\??\` goes and its `\` is `/`.
        #expect(
            withheld([file("d/a"), file("d/A"), link("w", .windowsSymlink, "\\??\\d\\A")]) == [2])
        #expect(withheld([file("d/a"), link("w", .windowsSymlink, "\\??\\d\\a")]).isEmpty)
        #expect(withheld([file("d/a"), link("w", .windowsSymlink, "\\??\\C:\\d\\a")]) == [1])
        // A link is one item whatever its directory flag says; nothing is planned beneath it,
        // and no target leads through it.
        let leaf = RAROutputPlan.plan([file("sub/x"), dirLink("a", "sub"), file("a/x")])
        #expect(leaf.paths[1] == "a")
        #expect(Set(leaf.withheld.keys) == [2])
        #expect(
            withheld([file("t/a"), link("s", .symlink, "t"), link("h", .hardLink, "s/a")]) == [2])
        #expect(
            withheld([file("t/a"), link("s", .symlink, "t"), link("l", .symlink, "s/a")]) == [2])
        #expect(withheld([file("t/a"), link("s", .symlink, "t"), link("l", .symlink, "s")]) == [2])
        #expect(
            withheld([
                file("t/a"),
                .init(path: "c", isDirectory: true, link: .init(.fileCopy, target: "t/a")),
            ]) == [1])
        // A target the header does not give is checked once written.
        #expect(withheld([file("a"), file("A"), link("s", .symlink, nil)]).isEmpty)
    }
}
