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
}
