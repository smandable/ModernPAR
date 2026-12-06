import Foundation
import Testing

@testable import ModernPARCore
@testable import ModernPARUI

/// The rule sheet's caption says what the matcher really does.
struct RuleEditorTests {
    @Test func thePatternCaptionMatchesTheMatcher() {
        #expect(
            RuleEditorView.patternHelp
                == "Wildcards * and ? are allowed, and [ ] for any one of a set of characters. Case is ignored."
        )
        func rule(_ pattern: String) -> PostProcessRule {
            PostProcessRule(name: "t", pattern: pattern, action: .openInFinder)
        }
        // * and ?
        #expect(rule("*.part??.rar").matches("show.part01.rar"))
        #expect(!rule("*.part??.rar").matches("show.part1.rar"))
        // [ ]
        #expect(rule("*.r[0-9][0-9]").matches("show.r07"))
        #expect(!rule("*.r[0-9][0-9]").matches("show.rar"))
        // Case is ignored.
        #expect(rule("*.RAR").matches("show.rar"))
        #expect(rule("*.zip").matches("SHOW.ZIP"))
    }
}
