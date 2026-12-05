import Testing

@testable import ModernPARCore

/// The status wording VoiceOver speaks and the status icon's tooltip shows (v1.2).
struct FileStatusTextTests {
    private static let allStatuses: [FileStatus] = [
        .pending, .checking, .ok, .recoverableMissing, .recoverableCorrupt,
        .unrecoverableMissing, .unrecoverableCorrupt, .recovered, .renamed(from: "old.bin"),
        .notInSet, .possibleError,
    ]

    @Test func everyFileStateHasItsOwnNonEmptyLabel() {
        let labels = Self.allStatuses.map(\.statusText)
        #expect(labels.allSatisfy { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
        #expect(Set(labels).count == Self.allStatuses.count, "\(labels)")
        // A rename without a known old name still reads as a rename, and differs from OK.
        #expect(FileStatus.renamed(from: "").statusText == "OK after renaming")
        #expect(FileStatus.renamed(from: "old.bin").statusText.contains("old.bin"))
    }

    @Test func labelsKeepTheRecoverableDistinction() {
        for status in Self.allStatuses where status.isRecoverable {
            #expect(status.statusText.contains("recoverable"), "\(status)")
        }
        for status: FileStatus in [.unrecoverableMissing, .unrecoverableCorrupt] {
            #expect(status.statusText.contains("cannot be recovered"), "\(status)")
        }
    }

    @Test func everyIconCategoryHasItsOwnNonEmptyLabel() {
        let icons: [StatusIcon] = [.neutral, .ok, .recoverable, .error, .notInVolumeSet]
        let labels = icons.map(\.statusText)
        #expect(labels.allSatisfy { !$0.isEmpty })
        #expect(Set(labels).count == icons.count)
    }

    @Test func blocksNeededReadsAsWords() {
        #expect(FileEntry.blocksNeededText(1) == "1 block needed")
        #expect(FileEntry.blocksNeededText(12) == "12 blocks needed")
    }
}
