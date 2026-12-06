import Foundation
import Testing

@testable import ModernPARUI

/// The file lists' stored column state: checksum lists keep theirs apart, and a value a
/// two-column list wrote into the set lists' store is discarded rather than restored. The
/// samples are what SwiftUI's `Table` wrote for these columns.
@MainActor
struct FileTableColumnStoreTests {
    let scratch = ScratchDefaults("file-table-columns")

    /// Written by the two-column checksum list at 600 points: Name took the whole width.
    static let twoColumn = Data(
        #"{"perColumnState":[{"base":{"explicit":{"_0":"name"}}},{"visibility":{"automatic":{}},"currentWidth":449},{"base":{"explicit":{"_0":"size"}}},{"visibility":{"automatic":{}},"currentWidth":90}]}"#
            .utf8)
    /// Written by a three-column set list.
    static let threeColumn = Data(
        #"{"perColumnState":[{"base":{"explicit":{"_0":"size"}}},{"currentWidth":140,"visibility":{"automatic":{}}},{"base":{"explicit":{"_0":"blocksNeeded"}}},{"currentWidth":140,"visibility":{"automatic":{}}},{"base":{"explicit":{"_0":"name"}}},{"currentWidth":197,"visibility":{"automatic":{}}}]}"#
            .utf8)
    /// A set list whose Blocks needed column the user hid.
    static let blocksHidden = Data(
        #"{"perColumnState":[{"base":{"explicit":{"_0":"name"}}},{"currentWidth":300,"visibility":{"automatic":{}}},{"base":{"explicit":{"_0":"blocksNeeded"}}},{"visibility":{"hidden":{}}}]}"#
            .utf8)
    /// Visibility only, no widths.
    static let visibilityOnly = Data(
        #"{"perColumnState":[{"base":{"explicit":{"_0":"size"}}},{"visibility":{"hidden":{}}}]}"#
            .utf8)

    @Test func checksumListsKeepTheirColumnsApart() {
        #expect(FileTableColumnStore.checksumListKey != FileTableColumnStore.setListKey)
    }

    @Test func aValueWrittenByATwoColumnListIsRecognised() {
        #expect(FileTableColumnStore.wasWrittenWithoutBlocksNeeded(Self.twoColumn))
    }

    @Test func threeColumnValuesAreKept() {
        #expect(!FileTableColumnStore.wasWrittenWithoutBlocksNeeded(Self.threeColumn))
        #expect(!FileTableColumnStore.wasWrittenWithoutBlocksNeeded(Self.blocksHidden))
        #expect(!FileTableColumnStore.wasWrittenWithoutBlocksNeeded(Self.visibilityOnly))
        #expect(!FileTableColumnStore.wasWrittenWithoutBlocksNeeded(Data("junk".utf8)))
    }

    @Test func aDamagedStoredValueFallsBackToTheDefaults() {
        let defaults = scratch.make()
        defer { scratch.removeAll() }
        defaults.set(Self.twoColumn, forKey: FileTableColumnStore.setListKey)
        FileTableColumnStore.discardTwoColumnState(in: defaults)
        #expect(defaults.object(forKey: FileTableColumnStore.setListKey) == nil)
    }

    @Test func aGoodStoredValueStays() {
        let defaults = scratch.make()
        defer { scratch.removeAll() }
        defaults.set(Self.threeColumn, forKey: FileTableColumnStore.setListKey)
        defaults.set(Self.twoColumn, forKey: FileTableColumnStore.checksumListKey)
        FileTableColumnStore.discardTwoColumnState(in: defaults)
        #expect(defaults.data(forKey: FileTableColumnStore.setListKey) == Self.threeColumn)
        #expect(defaults.data(forKey: FileTableColumnStore.checksumListKey) == Self.twoColumn)
    }
}
