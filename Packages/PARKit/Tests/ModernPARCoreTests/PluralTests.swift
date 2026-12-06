import Foundation
import Testing

@testable import ModernPARCore

/// Counts read as words with a real plural, never "file(s)".
struct PluralTests {
    @Test func oneIsSingularAndTheRestPlural() {
        #expect(Plural.count(1, "file") == "1 file")
        #expect(Plural.count(0, "file") == "0 files")
        #expect(Plural.count(2, "recovery block") == "2 recovery blocks")
        #expect(Plural.count(UInt32(1), "segment") == "1 segment")
    }

    @Test func anIrregularPluralIsUsedWhenGiven() {
        #expect(Plural.count(3, "entry", "entries") == "3 entries")
        #expect(Plural.word(1, "is", "are") == "is")
        #expect(Plural.word(4, "is", "are") == "are")
    }

    @Test func largeCountsAreGroupedLikeTheRestOfTheApp() {
        #expect(Plural.count(2002, "file") == "\(2002.formatted()) files")
    }
}
