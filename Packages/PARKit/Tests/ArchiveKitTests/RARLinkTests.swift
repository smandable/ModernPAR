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

    private func extract(_ archive: String) async throws -> (events: [EngineEvent], folder: URL) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("rar-links-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let anchor = folder.appendingPathComponent(archive)
        try FileManager.default.copyItem(
            at: Self.fixtures.appendingPathComponent(archive), to: anchor)
        let route = SessionRoute(
            mode: .extractArchive,
            folderBookmark: try? ScopedAccess.bookmark(for: folder),
            anchorBookmark: try ScopedAccess.bookmark(for: anchor))
        let stream = RARExtractor(trash: .unavailable).extract(
            route, options: ExtractOptions(segmentDisposal: .deletePermanently),
            password: CountingPasswordProvider(nil), conflicts: AutoConflictResolver(.cancel))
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

    /// An entry beneath a link's name goes to a folder of its own beside the link, never
    /// through it (the link here points back at the destination).
    @Test func nothingIsWrittenThroughALink() async throws {
        let (events, folder) = try await extract("link-paths.rar")
        defer { try? FileManager.default.removeItem(at: folder) }
        guard case .finished(.success(let summary)) = events.last else {
            Issue.record("did not succeed: \(events.suffix(3))")
            return
        }
        #expect(summary.payloadFullyDelivered)
        let out = folder.appendingPathComponent("link-paths")
        #expect(linkTarget(out.appendingPathComponent("lnk")) == ".")
        #expect(
            try String(contentsOf: out.appendingPathComponent("lnk 2/f.txt"), encoding: .utf8)
                == "f\n")
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: out.path).sorted()
                == ["after.txt", "lnk", "lnk 2"])
    }

    /// A hard link, file copy or symlink whose target name, looked up on this disk, would
    /// reach a renamed twin is not made; one whose target is exactly the entry it names is.
    /// Links that each point up, with a file beneath both: everything stays inside the output
    /// (each entry is written to its own planned place, never through a link).
    @Test func aChainOfLinksCannotLeadOutOfTheOutput() async throws {
        let (events, folder) = try await extract("link-chain.rar")
        defer { try? FileManager.default.removeItem(at: folder) }
        guard case .finished(.success) = events.last else {
            Issue.record("did not succeed: \(events.suffix(3))")
            return
        }
        // (A full delivery: the archive itself is gone, as asked.)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        #expect(names == ["dir"], "got \(names)")
        // One top-level item, so it is placed as it is.
        let out = folder.appendingPathComponent("dir")
        let written = (FileManager.default.subpaths(atPath: out.path) ?? []).filter {
            $0.hasSuffix("poc.txt")
        }
        #expect(written.count == 1, "got \(written)")
        for path in written {
            let resolved = out.appendingPathComponent(path).resolvingSymlinksInPath().path
            #expect(resolved.hasPrefix(out.resolvingSymlinksInPath().path + "/"), "\(resolved)")
        }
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
        // A symlink resolves from its own folder, through folders by name.
        #expect(withheld([file("d/a"), file("d/A"), link("d/s", .symlink, "A")]) == [2])
        #expect(withheld([file("d/a"), file("d/A"), link("d/s", .symlink, "a")]).isEmpty)
        #expect(withheld([file("d/a"), file("d/A"), link("e/s", .symlink, "../d/A")]) == [2])
        // Through a folder that was renamed away from the name.
        #expect(
            withheld([file("n"), file("N/in"), link("s", .symlink, "N/in")]) == [2])
        #expect(withheld([file("n"), file("N/in"), link("N/s", .symlink, "in")]).isEmpty)
        // Twin folders are one folder: either spelling reaches it.
        #expect(withheld([file("D/x"), file("d/y"), link("s", .symlink, "D/y")]).isEmpty)
        // Nothing of the archive's there, or outside the destination: left as it is.
        #expect(withheld([file("a"), file("A"), link("s", .symlink, "zz")]).isEmpty)
        #expect(withheld([file("a"), file("A"), link("s", .symlink, "/etc/a")]).isEmpty)
        #expect(withheld([file("a"), file("A"), link("s", .symlink, "../../a")]).isEmpty)
        // Hard links and copies give an archive name.
        #expect(withheld([file("a"), file("A"), link("h", .reference, "A")]) == [2])
        #expect(withheld([file("a"), file("A"), link("h", .reference, "./a")]).isEmpty)
        #expect(withheld([file("a"), link("h", .reference, "..")]) == [1])
        // A target the header does not give is a risk only once something was renamed.
        #expect(withheld([file("a"), link("s", .symlink, nil)]).isEmpty)
        #expect(withheld([file("a"), file("A"), link("s", .symlink, nil)]) == [2])
    }
}
