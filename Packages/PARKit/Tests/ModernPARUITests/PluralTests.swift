import Testing

@testable import ModernPARUI

/// Counts read as words do: "1 file", "3 files", never "file(s)".
struct PluralTests {
    @Test func oneIsSingular() {
        #expect(Plural.count(1, "file") == "1 file")
        #expect(Plural.count(1, "recovery file") == "1 recovery file")
    }

    @Test func anyOtherCountIsPlural() {
        #expect(Plural.count(0, "file") == "0 files")
        #expect(Plural.count(5, "recovery file") == "5 recovery files")
        #expect(Plural.count(2, "entry", plural: "entries") == "2 entries")
    }
}
