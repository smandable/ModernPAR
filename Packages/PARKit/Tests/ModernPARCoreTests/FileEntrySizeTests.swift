import Foundation
import Testing

@testable import ModernPARCore

/// A row says whether its size is known: a row built without one (a checksum list's entry
/// before its check) shows a dash, one built with a size shows it, 0 included.
struct FileEntrySizeTests {
    @Test func aRowWithoutASizeShowsADash() {
        let row = FileEntry(name: "a.bin")
        #expect(!row.sizeIsKnown)
        #expect(row.sizeBytes == 0)
        #expect(row.sizeText == "—")
    }

    @Test func aRowWithASizeShowsIt() {
        let empty = FileEntry(name: "e.bin", sizeBytes: 0)
        #expect(empty.sizeIsKnown)
        #expect(empty.sizeText == UInt64(0).formatted(.byteCount(style: .file)))
        let full = FileEntry(name: "f.bin", sizeBytes: 120_000)
        #expect(full.sizeText == UInt64(120_000).formatted(.byteCount(style: .file)))
    }
}
