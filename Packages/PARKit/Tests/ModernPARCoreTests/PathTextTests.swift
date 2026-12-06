import Testing

@testable import ModernPARCore

/// A `/` or `\` followed by a combining mark is one Swift character, but still a separator to
/// the disk and the engines.
struct PathTextTests {
    @Test func aSlashBeforeACombiningMarkStillDividesTheName() {
        #expect(PathText.parts("../\u{301}x") == ["..", "\u{301}x"])
        #expect(PathText.parts("/a//\u{301}b/") == ["a", "\u{301}b"])
        #expect(
            PathText.parts("/a//\u{301}b/", omittingEmpty: false)
                == ["", "a", "", "\u{301}b", ""])
        #expect(PathText.parts("") == [])
        #expect(PathText.parts("", omittingEmpty: false) == [""])
        #expect(PathText.lastPart("d/../\u{301}b") == "\u{301}b")
        #expect(PathText.lastPart("plain") == "plain")
        #expect(PathText.lastPart("a/\u{301}") == "\u{301}")
        #expect(PathText.lastPart("a/") == "")
        #expect(PathText.containsSlash("a/\u{301}b"))
        #expect(!PathText.containsSlash("a\u{301}b"))
    }

    @Test func prefixesAndBackslashesAreReadOneScalarAtATime() {
        #expect(PathText.hasPrefix("/\u{301}x", "/"))
        #expect(PathText.hasPrefix("\\??\\\u{301}x", "\\??\\"))
        #expect(!PathText.hasPrefix("x/", "/"))
        #expect(PathText.hasSuffix("a/\u{301}", "\u{301}"))
        #expect(PathText.hasSuffix("a\u{301}/", "/"))
        #expect(!PathText.hasSuffix("a/\u{301}", "/"))
        #expect(PathText.slashed("a\\\u{301}b\\c") == "a/\u{301}b/c")
        #expect(PathText.removingPrefix("\\??\\", from: "\\??\\\u{301}x") == "\u{301}x")
        #expect(PathText.removingPrefix("/", from: "x") == nil)
    }
}
