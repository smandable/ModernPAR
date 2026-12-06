import Testing

@testable import ModernPARUI

/// Counts read as words do: "1 file", "3 files", never "file(s)".
struct CountTextTests {
    @Test func oneIsSingular() {
        #expect(CountText.make(1, "file") == "1 file")
        #expect(CountText.make(1, "recovery file") == "1 recovery file")
    }

    @Test func anyOtherCountIsPlural() {
        #expect(CountText.make(0, "file") == "0 files")
        #expect(CountText.make(5, "recovery file") == "5 recovery files")
        #expect(CountText.make(2, "entry", plural: "entries") == "2 entries")
    }
}
