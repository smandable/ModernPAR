import Foundation
import ModernPARCore
import SwiftUI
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

    /// Written by a released version: Name, Size and Blocks needed a third of the list each.
    static let released = Data(
        #"{"perColumnState":[{"base":{"explicit":{"_0":"name"}}},{"currentWidth":210,"visibility":{"automatic":{}}},{"base":{"explicit":{"_0":"size"}}},{"currentWidth":210,"visibility":{"automatic":{}}},{"base":{"explicit":{"_0":"blocksNeeded"}}},{"currentWidth":210,"visibility":{"hidden":{}}}]}"#
            .utf8)

    @Test func aReleasedLayoutLosesItsWidthsAndKeepsTheRest() throws {
        let stripped = try #require(FileTableColumnStore.withoutWidths(Self.released))
        let text = String(decoding: stripped, as: UTF8.self)
        #expect(!text.contains("currentWidth"))
        #expect(text.contains("hidden"))
        #expect(text.contains("blocksNeeded"))
        // Still a value the table can read.
        let decoded = try JSONDecoder().decode(
            TableColumnCustomization<FileEntry>.self, from: stripped)
        #expect(decoded[visibility: "blocksNeeded"] == .hidden)
        #expect(decoded[visibility: "name"] == .automatic)
    }

    @Test func theWidthResetRunsOnce() {
        let defaults = scratch.make()
        defer { scratch.removeAll() }
        defaults.set(Self.released, forKey: FileTableColumnStore.setListKey)
        FileTableColumnStore.resetWidthsForNewLayout(in: defaults)
        let once = defaults.data(forKey: FileTableColumnStore.setListKey)
        #expect(once.map { String(decoding: $0, as: UTF8.self).contains("currentWidth") } == false)
        // Widths the user sets after the reset are kept.
        defaults.set(Self.threeColumn, forKey: FileTableColumnStore.setListKey)
        FileTableColumnStore.resetWidthsForNewLayout(in: defaults)
        #expect(defaults.data(forKey: FileTableColumnStore.setListKey) == Self.threeColumn)
    }

    @Test func aFreshCopyHasNothingToReset() {
        let defaults = scratch.make()
        defer { scratch.removeAll() }
        FileTableColumnStore.resetWidthsForNewLayout(in: defaults)
        #expect(defaults.object(forKey: FileTableColumnStore.setListKey) == nil)
        #expect(
            defaults.integer(forKey: FileTableColumnStore.layoutVersionKey)
                == FileTableColumnStore.layoutVersion)
    }

    @Test func junkIsDiscardedRatherThanKept() {
        let defaults = scratch.make()
        defer { scratch.removeAll() }
        defaults.set(Data("junk".utf8), forKey: FileTableColumnStore.setListKey)
        FileTableColumnStore.resetWidthsForNewLayout(in: defaults)
        #expect(defaults.object(forKey: FileTableColumnStore.setListKey) == nil)
    }
}
