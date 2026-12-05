import Foundation
import Testing

@testable import ModernPARCore
@testable import ModernPARUI

/// Which files the verify list's Show in Finder and Quick Look hand over (v1.2): the file the
/// engine verified, inside the set folder, never a missing row.
@MainActor
struct MemberFileActionsTests {
    private func makeFolder(_ files: [String]) throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "MemberFileActionsTests-\(UUID().uuidString)", isDirectory: true)
        for file in files {
            let url = folder.appendingPathComponent(file)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }
        return folder
    }

    private func row(ascii: String, unicode: String? = nil, status: FileStatus = .ok) -> FileEntry {
        let id = MD5Digest.hash(Data(ascii.utf8))
        let d = Par2FileDescription(
            fileID: id, fileMD5: id, md5of16k: id, length: 1, asciiName: ascii,
            unicodeName: unicode, fileIDVerified: true)
        return ParSet.row(id: id, for: d, status: status)
    }

    private func names(_ urls: [URL], in folder: URL) -> [String] {
        let base = folder.standardizedFileURL.path + "/"
        return urls.map { String($0.standardizedFileURL.path.dropFirst(base.count)) }
    }

    @Test func membersInSubfoldersOpenAtTheirRelativePaths() throws {
        let folder = try makeFolder(["Disc 1/Träck 01.flac", "Disc 1/Extras/notes.txt", "top.bin"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let rows = [
            row(ascii: "Disc 1/Träck 01.flac"), row(ascii: "Disc 1/Extras/notes.txt"),
            row(ascii: "top.bin"), row(ascii: "Disc 2/gone.bin", status: .recoverableMissing),
        ]
        #expect(MemberFileActions.canOpen(rows, setFolder: folder))
        let found = MemberFileActions.urls(of: rows, in: folder, readable: true)
        #expect(
            names(found, in: folder) == [
                "Disc 1/Träck 01.flac", "Disc 1/Extras/notes.txt", "top.bin",
            ])
    }

    @Test func aMemberReachedThroughALinkOutOfTheSetIsNotHandedOver() throws {
        let folder = try makeFolder(["inside.bin"])
        let outside = try makeFolder(["secret.bin"])
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: outside)
        }
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("link"), withDestinationURL: outside)
        let found = MemberFileActions.urls(
            of: [row(ascii: "link/secret.bin"), row(ascii: "inside.bin")], in: folder,
            readable: true)
        #expect(names(found, in: folder) == ["inside.bin"])
    }

    @Test func aUnicodeAliasOpensTheVerifiedFileNotTheAlias() throws {
        let folder = try makeFolder(["real.bin", "alias.bin"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let found = MemberFileActions.urls(
            of: [row(ascii: "real.bin", unicode: "alias.bin")], in: folder, readable: true)
        #expect(names(found, in: folder) == ["real.bin"])
    }

    @Test func translatedNamesOpenAtTheTranslatedPath() throws {
        let folder = try makeFolder(["sub/file.bin", "ctl%01x.bin", "%2Fetc/passwd"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let rows = [
            row(ascii: "sub\\file.bin"), row(ascii: "ctl\u{01}x.bin"), row(ascii: "/etc/passwd"),
        ]
        let found = MemberFileActions.urls(of: rows, in: folder, readable: false)
        #expect(names(found, in: folder) == ["sub/file.bin", "ctl%01x.bin", "%2Fetc/passwd"])
    }

    @Test func missingRowsAndAbsentFilesAreLeftOut() throws {
        let folder = try makeFolder(["here.bin"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let rows = [
            row(ascii: "here.bin"), row(ascii: "gone.bin"),
            row(ascii: "here.bin", status: .recoverableMissing),
        ]
        #expect(
            names(MemberFileActions.urls(of: rows, in: folder, readable: false), in: folder) == [
                "here.bin"
            ])
        #expect(MemberFileActions.canOpen(rows, setFolder: folder))
        #expect(!MemberFileActions.canOpen(rows, setFolder: nil))
    }

    @Test func par1AndArchiveRowsUseTheirOwnName() throws {
        let folder = try makeFolder(["plain.bin"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let found = MemberFileActions.urls(
            of: [FileEntry(name: "plain.bin", status: .ok)], in: folder, readable: true)
        #expect(names(found, in: folder) == ["plain.bin"])
    }

    @Test func oneActionTakesAtMostMaxItemsFiles() throws {
        let count = MemberFileActions.maxItems + 20
        let files = (0..<count).map { "f\($0).bin" }
        let folder = try makeFolder(files)
        defer { try? FileManager.default.removeItem(at: folder) }
        let rows = files.map { FileEntry(name: $0, status: .ok) }
        let found = MemberFileActions.urls(of: rows, in: folder, readable: false)
        #expect(names(found, in: folder) == Array(files.prefix(MemberFileActions.maxItems)))
    }

    @Test func aMostlyAbsentSelectionStopsCheckingAfterMaxRowsChecked() throws {
        let folder = try makeFolder(["late.bin"])
        defer { try? FileManager.default.removeItem(at: folder) }
        // Missing rows cost no disk check and do not count; absent files do.
        let missing = (0..<50).map { FileEntry(name: "m\($0)", status: .recoverableMissing) }
        let absent = (0..<MemberFileActions.maxRowsChecked).map {
            FileEntry(name: "gone\($0).bin", status: .ok)
        }
        let late = FileEntry(name: "late.bin", status: .ok)
        #expect(
            MemberFileActions.urls(of: missing + absent + [late], in: folder, readable: false)
                .isEmpty)
        #expect(
            MemberFileActions.urls(
                of: missing + absent.dropLast() + [late], in: folder, readable: false
            ).count == 1)
    }
}

extension MemberFileActionsTests {
    @Test func aLargerSelectionIsReportedInTheLogAndTheMenuTitles() throws {
        let count = MemberFileActions.maxItems * 5
        let files = (0..<count).map { "f\($0).bin" }
        let folder = try makeFolder(Array(files.prefix(MemberFileActions.maxItems + 1)))
        defer { try? FileManager.default.removeItem(at: folder) }
        let rows = files.map { FileEntry(name: $0, status: .ok) }
        let found = MemberFileActions.lookUp(rows, in: folder, readable: false)
        #expect(found.urls.count == MemberFileActions.maxItems)
        #expect(found.candidates == count)
        #expect(
            MemberFileActions.limitNote(found, action: "Show in Finder")
                == "Show in Finder took the first 100 of 500 selected files.")
        #expect(
            MemberFileActions.title("Show in Finder", selected: count) == "Show First 100 in Finder"
        )
        #expect(MemberFileActions.title("Quick Look", selected: count) == "Quick Look First 100")
        // Within the limit: plain titles, no log line.
        #expect(MemberFileActions.title("Quick Look", selected: 100) == "Quick Look")
        let few = MemberFileActions.lookUp(Array(rows.prefix(3)), in: folder, readable: false)
        #expect(MemberFileActions.limitNote(few, action: "Quick Look") == nil)
    }

    @Test func aSelectionMostlyGoneFromDiskSaysWhereItStoppedLooking() throws {
        let folder = try makeFolder([])
        defer { try? FileManager.default.removeItem(at: folder) }
        let rows = (0..<(MemberFileActions.maxRowsChecked + 5)).map {
            FileEntry(name: "gone\($0).bin", status: .ok)
        }
        let found = MemberFileActions.lookUp(rows, in: folder, readable: true)
        #expect(found.urls.isEmpty)
        #expect(found.checked == MemberFileActions.maxRowsChecked)
        #expect(
            MemberFileActions.limitNote(found, action: "Quick Look")
                == "Quick Look checked the first \(1_000.formatted()) of \(1_005.formatted()) selected files and found none of them on disk."
        )
    }
}

/// Which list the app's one Quick Look panel belongs to (v1.2).
@MainActor
struct QuickLookOwnerTests {
    @Test func onlyTheListShowingThePanelCanReleaseOrCloseIt() {
        let owner = QuickLookOwner()
        let a = UUID()
        let b = UUID()
        owner.claim(a)
        // Another list takes the panel over; the first list's preview going away must not
        // clear the new owner.
        owner.claim(b)
        owner.release(a)
        #expect(owner.isShowing)
        owner.close(ifOwnedBy: a)
        #expect(owner.isShowing)
        owner.close(ifOwnedBy: b)
        #expect(!owner.isShowing)
        owner.claim(a)
        owner.release(a)
        #expect(!owner.isShowing)
    }
}
