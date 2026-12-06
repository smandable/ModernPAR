import Foundation
import Testing

@testable import ModernPARCore

/// Where the verify list's Show in Finder and Quick Look look for a file (v1.2).
struct SetMemberLocationTests {
    private let folder = URL(fileURLWithPath: "/Users/someone/Downloads/Set", isDirectory: true)

    @Test func plainAndSubfolderNamesResolveInsideTheSetFolder() {
        #expect(
            SetMemberLocation.url(ofMember: "movie.r01", inSetFolder: folder)?.path
                == "/Users/someone/Downloads/Set/movie.r01")
        #expect(
            SetMemberLocation.url(ofMember: "disc 1/track 02.flac", inSetFolder: folder)?.path
                == "/Users/someone/Downloads/Set/disc 1/track 02.flac")
    }

    @Test func namesThatLeaveTheFolderAreRefused() {
        for name in ["", "../escape.bin", "a/../../escape.bin", "..", ".", "./"] {
            #expect(SetMemberLocation.url(ofMember: name, inSetFolder: folder) == nil, "\(name)")
        }
        #expect(SetMemberLocation.url(ofMember: "../\u{301}x", inSetFolder: folder) == nil)
        #expect(
            SetMemberLocation.url(ofMember: "\u{301}d/x", inSetFolder: folder)?.path
                == "/Users/someone/Downloads/Set/\u{301}d/x")
        // A sibling folder sharing the set folder's name as a prefix is still outside.
        #expect(SetMemberLocation.url(ofMember: "../Set2/x", inSetFolder: folder) == nil)
    }

    @Test func onlyMissingFilesHaveNothingToShow() {
        let missing: [FileStatus] = [.recoverableMissing, .unrecoverableMissing]
        let present: [FileStatus] = [
            .pending, .checking, .ok, .recoverableCorrupt, .unrecoverableCorrupt, .recovered,
            .renamed(from: "old"), .notInSet, .possibleError,
        ]
        for status in missing { #expect(status.isMissingFromDisk, "\(status)") }
        for status in present { #expect(!status.isMissingFromDisk, "\(status)") }
    }

    // MARK: - The file the engine verified

    private func description(ascii: String, unicode: String? = nil) -> Par2FileDescription {
        let id = MD5Digest.hash(Data(ascii.utf8))
        return Par2FileDescription(
            fileID: id, fileMD5: id, md5of16k: id, length: 10, asciiName: ascii,
            unicodeName: unicode, fileIDVerified: true)
    }

    private func row(ascii: String, unicode: String? = nil) -> FileEntry {
        let d = description(ascii: ascii, unicode: unicode)
        return ParSet.row(id: d.fileID, for: d, status: .ok)
    }

    @Test func aUnicodeAliasIsShownButTheVerifiedFileIsFound() {
        // A crafted set can give a file a Unicode name that is another file in the folder; the
        // engine verifies the ASCII-field name, so that is the file to show.
        let entry = row(ascii: "real.bin", unicode: "alias.bin")
        #expect(entry.name == "alias.bin")
        #expect(entry.nameOnDisk == "real.bin")
    }

    @Test func namesTheEngineTranslatesAreFoundAtTheTranslatedPath() {
        #expect(row(ascii: "sub\\file.bin").nameOnDisk == "sub/file.bin")
        #expect(row(ascii: "ctl\u{01}x.bin").nameOnDisk == "ctl%01x.bin")
        #expect(row(ascii: "/etc/passwd").nameOnDisk == "%2Fetc/passwd")
        #expect(row(ascii: "../escape.bin").nameOnDisk == "%2E%2E/escape.bin")
        // The translated names stay inside the set folder.
        for ascii in ["/etc/passwd", "../escape.bin", "a\\..\\..\\b"] {
            let url = SetMemberLocation.url(
                ofMember: row(ascii: ascii).nameOnDisk, inSetFolder: folder)
            #expect(url?.path.hasPrefix(folder.path + "/") == true, "\(ascii)")
        }
    }

    @Test func plainNamesNeedNoSeparateDiskName() {
        let entry = row(ascii: "movie.part1.rar")
        #expect(entry.diskName == nil)
        #expect(entry.nameOnDisk == "movie.part1.rar")
        // A Unicode name that matches the ASCII field also needs none.
        #expect(row(ascii: "naïve.bin", unicode: "naïve.bin").diskName == nil)
    }

    @Test func namesThatDifferOnlyInNormalizationKeepTheEnginesBytes() {
        // "é" decomposed (NFD) in the ASCII field, precomposed (NFC) in the Unicode name: equal
        // as Swift strings, different files on a normalization-sensitive volume.
        let nfd = "caf\u{0065}\u{0301}.bin"
        let nfc = "caf\u{00E9}.bin"
        #expect(nfd == nfc)  // canonical equivalence: why bytes must be compared
        let entry = row(ascii: nfd, unicode: nfc)
        #expect(entry.diskName != nil)
        #expect(Array(entry.nameOnDisk.utf8) == Array(nfd.utf8))
        #expect(Array(entry.name.utf8) == Array(nfc.utf8))
    }

    @Test func translationMatchesTheEnginesRules() {
        #expect(Par2LocalName.translate("plain.bin") == "plain.bin")
        #expect(Par2LocalName.translate("/../x.bin") == "%2F%2E%2E/x.bin")
        #expect(Par2LocalName.translate("../../x") == "%2E%2E/%2E%2E/x")
        #expect(Par2LocalName.translate("..bin") == "..bin")
    }
}
