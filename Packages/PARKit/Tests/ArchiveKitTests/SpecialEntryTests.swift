import Foundation
import ModernPARCore
import Testing
import zlib

@testable import ArchiveKit

/// Zip and 7z entries whose Unix mode asks for something other than a file, folder or link (a
/// FIFO, a device), or for a folder nobody may open. (libarchive's zip reader already turns a
/// FIFO entry into an ordinary file; its 7z reader keeps the mode as stored.) Only files, folders and links are ever
/// written, and everything written stays readable and removable by its owner, so neither the
/// output nor a staging folder left behind by a failed run can be stuck.
struct SpecialEntryTests {

    private func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("special-entries-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Removes `folder` even if a test left something in it without permissions.
    private func remove(_ folder: URL) {
        if let paths = FileManager.default.enumerator(atPath: folder.path) {
            for case let path as String in paths {
                chmod(folder.appendingPathComponent(path).path, 0o700)
            }
        }
        chmod(folder.path, 0o700)
        try? FileManager.default.removeItem(at: folder)
    }

    /// A stored zip made "on Unix", so each entry's mode is its Unix mode.
    private func zip(_ entries: [(name: String, mode: Int, data: Data)]) -> Data {
        func le16(_ v: Int) -> Data { Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)]) }
        func le32(_ v: Int) -> Data { le16(v & 0xFFFF) + le16((v >> 16) & 0xFFFF) }
        var body = Data()
        var directory = Data()
        for entry in entries {
            let name = Data(entry.name.utf8)
            let crc = entry.data.withUnsafeBytes {
                Int(crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count)))
            }
            let offset = body.count
            let common =
                le16(20) + le16(0x0800) + le16(0) + le16(0) + le16(0x21) + le32(crc)
                + le32(entry.data.count) + le32(entry.data.count) + le16(name.count) + le16(0)
            body += le32(0x0403_4b50) + common + name + entry.data
            directory +=
                le32(0x0201_4b50) + le16(3 << 8 | 20) + common + le16(0) + le16(0) + le16(0)
                + le32(entry.mode << 16) + le32(offset) + name
        }
        let end =
            le32(0x0605_4b50) + le16(0) + le16(0) + le16(entries.count) + le16(entries.count)
            + le32(directory.count) + le32(body.count) + le16(0)
        return body + directory + end
    }

    private func extract(_ archive: URL, conflicts: ConflictPolicy = .cancel) async throws
        -> [EngineEvent]
    {
        let route = SessionRoute(
            mode: .extractArchive,
            folderBookmark: try? ScopedAccess.bookmark(for: archive.deletingLastPathComponent()),
            anchorBookmark: try ScopedAccess.bookmark(for: archive))
        var events: [EngineEvent] = []
        let extractor: any ArchiveExtractor =
            archive.pathExtension == "7z"
            ? SevenZipExtractor(trash: .unavailable) : ZipExtractor(trash: .unavailable)
        for await event in extractor.extract(
            route, options: ExtractOptions(), password: CountingPasswordProvider(nil),
            conflicts: AutoConflictResolver(conflicts))
        {
            events.append(event)
        }
        return events
    }

    private func fileType(_ url: URL) -> mode_t? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return info.st_mode & S_IFMT
    }

    private func permissions(_ url: URL) -> mode_t? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return info.st_mode & 0o7777
    }

    @Test func aDeviceEntryIsSkippedAndNeverCreated() async throws {
        let folder = try scratch()
        defer { remove(folder) }
        let archive = folder.appendingPathComponent("special.zip")
        try zip([
            ("ok.txt", 0o100644, Data("ok\n".utf8)),
            ("pipe", 0o010644, Data()),
            ("chardev", 0o020644, Data()),
            ("blockdev", 0o060644, Data()),
        ]).write(to: archive)

        let events = try await extract(archive)
        guard case .finished(.success(let summary)) = events.last else {
            Issue.record("did not succeed: \(events.suffix(3))")
            return
        }
        #expect(!summary.payloadFullyDelivered)
        let out = folder.appendingPathComponent("special")
        #expect(fileType(out.appendingPathComponent("ok.txt")) == S_IFREG)
        // The zip reader hands the pipe entry over as an ordinary (empty) file.
        #expect(fileType(out.appendingPathComponent("pipe")) == S_IFREG)
        for name in ["chardev", "blockdev"] {
            #expect(fileType(out.appendingPathComponent(name)) == nil, "\(name) was created")
        }
        let lines = events.compactMap { if case .logLine(let line) = $0 { line } else { nil } }
        #expect(lines.contains("Skipped \"chardev\" (a device, not a file)."))
    }

    @Test func aFolderWithNoPermissionsIsStillOpenToItsOwner() async throws {
        let folder = try scratch()
        defer { remove(folder) }
        let archive = folder.appendingPathComponent("locked.zip")
        try zip([
            ("locked/", 0o040000, Data()),
            ("locked/f.txt", 0o000000, Data("x\n".utf8)),
            ("other.txt", 0o104755, Data("y\n".utf8)),
        ]).write(to: archive)

        let events = try await extract(archive)
        guard case .finished(.success) = events.last else {
            Issue.record("did not succeed: \(events.suffix(3))")
            return
        }
        let out = folder.appendingPathComponent("locked")
        let locked = out.appendingPathComponent("locked")
        #expect(permissions(locked).map { $0 & 0o700 == 0o700 } == true)
        #expect(
            permissions(locked.appendingPathComponent("f.txt")).map { $0 & 0o600 == 0o600 }
                == true)
        #expect(
            try String(contentsOf: locked.appendingPathComponent("f.txt"), encoding: .utf8)
                == "x\n")
        // No set-user-ID or other special bits come along.
        #expect(permissions(out.appendingPathComponent("other.txt")) == 0o755)
    }

    /// A run that places nothing removes its staging folder, whatever the modes inside.
    @Test func aRunThatPlacesNothingLeavesNoStagingBehind() async throws {
        let folder = try scratch()
        defer { remove(folder) }
        let archive = folder.appendingPathComponent("locked.zip")
        try zip([
            ("locked/", 0o040000, Data()),
            ("locked/f.txt", 0o000000, Data("x\n".utf8)),
            ("b.txt", 0o100644, Data("b\n".utf8)),
        ]).write(to: archive)
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("locked"), withIntermediateDirectories: false)

        let events = try await extract(archive, conflicts: .cancel)
        #expect(
            events.last.map { if case .finished(.failure(.cancelled)) = $0 { true } else { false } }
                == true)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(!names.contains { $0.hasPrefix(ExtractPlacement.stagingPrefix) }, "got \(names)")
    }

    @Test func a7zNamedPipeIsSkippedAndALockedFolderOpened() async throws {
        let folder = try scratch()
        defer { remove(folder) }
        let archive = folder.appendingPathComponent("special-modes.7z")
        try FileManager.default.copyItem(
            at: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("Fixtures/7z/special-modes.7z"),
            to: archive)

        let events = try await extract(archive)
        guard case .finished(.success(let summary)) = events.last else {
            Issue.record("did not succeed: \(events.suffix(3))")
            return
        }
        #expect(!summary.payloadFullyDelivered)
        let out = folder.appendingPathComponent("special-modes")
        #expect(fileType(out.appendingPathComponent("pipe")) == nil)
        #expect(fileType(out.appendingPathComponent("ok.txt")) == S_IFREG)
        let locked = out.appendingPathComponent("locked")
        #expect(permissions(locked).map { $0 & 0o700 == 0o700 } == true)
        #expect(
            try String(contentsOf: locked.appendingPathComponent("f.txt"), encoding: .utf8)
                == "x\n")
        let lines = events.compactMap { if case .logLine(let line) = $0 { line } else { nil } }
        #expect(lines.contains("Skipped \"pipe\" (a named pipe, not a file)."))
    }

    /// RAR restores Unix modes as stored; set-user-ID, set-group-ID and sticky bits are not
    /// kept, so an extracted program never runs as whoever owns it.
    @Test func aRARProgramNeverArrivesSetUserID() async throws {
        let folder = try scratch()
        defer { remove(folder) }
        let archive = folder.appendingPathComponent("special-modes.rar")
        try FileManager.default.copyItem(
            at: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("Fixtures/rar/special-modes.rar"),
            to: archive)
        let route = SessionRoute(
            mode: .extractArchive,
            folderBookmark: try? ScopedAccess.bookmark(for: folder),
            anchorBookmark: try ScopedAccess.bookmark(for: archive))
        var events: [EngineEvent] = []
        for await event in RARExtractor(trash: .unavailable).extract(
            route, options: ExtractOptions(), password: CountingPasswordProvider(nil),
            conflicts: AutoConflictResolver(.cancel))
        {
            events.append(event)
        }
        guard case .finished(.success) = events.last else {
            Issue.record("did not succeed: \(events.suffix(3))")
            return
        }
        let out = folder.appendingPathComponent("special-modes")
        #expect(permissions(out.appendingPathComponent("suid")) == 0o755)
        #expect(permissions(out.appendingPathComponent("sgid")) == 0o755)
        #expect(permissions(out.appendingPathComponent("sticky")) == 0o777)
        #expect(permissions(out.appendingPathComponent("sticky/f.txt")) == 0o644)
    }

    @Test func aLockedRARFolderComesOutOpenable() async throws {
        let folder = try scratch()
        defer { remove(folder) }
        let archive = folder.appendingPathComponent("locked-folder.rar")
        try FileManager.default.copyItem(
            at: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("Fixtures/rar/locked-folder.rar"),
            to: archive)
        let route = SessionRoute(
            mode: .extractArchive,
            folderBookmark: try? ScopedAccess.bookmark(for: folder),
            anchorBookmark: try ScopedAccess.bookmark(for: archive))
        var events: [EngineEvent] = []
        for await event in RARExtractor(trash: .unavailable).extract(
            route, options: ExtractOptions(), password: CountingPasswordProvider(nil),
            conflicts: AutoConflictResolver(.cancel))
        {
            events.append(event)
        }
        guard case .finished(.success) = events.last else {
            Issue.record("did not succeed: \(events.suffix(3))")
            return
        }
        let locked = folder.appendingPathComponent("locked-folder/locked")
        #expect(permissions(locked).map { $0 & 0o700 == 0o700 } == true)
        #expect(
            try String(contentsOf: locked.appendingPathComponent("f.txt"), encoding: .utf8)
                == "x\n")
    }
}
