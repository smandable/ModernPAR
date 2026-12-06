import Foundation
import Testing

@testable import ModernPARCore
@testable import ModernPARUI

/// The facts strip: counts grouped like the rest of the app, a tooltip with the whole line,
/// one spoken line, and a shorter set of facts for a narrow window.
@MainActor
struct SetHeaderTests {
    static let par2 = ParSet(
        kind: .par2, sliceSizeBytes: 2048, sourceBlockCount: 2002, recoveryBlocksAvailable: 1200,
        files: (0..<5).map { FileEntry(name: "f\($0)", sizeBytes: 600_000) })

    @Test func countsAreGrouped() {
        let texts = SetHeader.facts(for: Self.par2).map(\.text)
        #expect(texts.contains("\(2002.formatted()) source"))
        #expect(texts.contains { $0.hasPrefix("\(1200.formatted()) recovery (") })
        #expect(texts.contains("5 files"))
    }

    @Test func theTooltipHasTheWholeLine() {
        let facts = SetHeader.facts(for: Self.par2)
        let line = SetHeader.fullLine(facts)
        #expect(line.hasPrefix("PAR2 set · 5 files · "))
        #expect(line.contains(" · \(2002.formatted()) source · "))
        #expect(facts.count == 6)
    }

    @Test func voiceOverHearsEveryFactInOneLine() {
        let spoken = SetHeader.spokenLine(SetHeader.facts(for: Self.par2))
        #expect(spoken.hasPrefix("PAR2 set, 5 files, "))
        #expect(spoken.contains("\(2002.formatted()) source blocks"))
        #expect(spoken.contains("\(1200.formatted()) recovery blocks, "))
        #expect(spoken.hasSuffix(" redundancy"))
    }

    @Test func aNarrowWindowKeepsFilesSizeAndRecovery() {
        let compact = SetHeader.facts(for: Self.par2).filter {
            SetHeader.compactKinds.contains($0.kind)
        }
        #expect(compact.map(\.kind) == [.files, .size, .recovery])
    }

    @Test func aPAR1SetHasNoBlockFacts() {
        let facts = SetHeader.facts(for: ParSet(kind: .par1, files: [FileEntry(name: "a")]))
        #expect(facts.map(\.text).prefix(2) == ["PAR1 set", "1 file"])
        #expect(facts.count == 3)
    }

    @Test func anUncountedRecoveryShowsADash() {
        let set = ParSet(kind: .par2, sourceBlockCount: 10, recoveryCountKnown: false)
        let recovery = SetHeader.facts(for: set).last
        #expect(recovery?.text == "— recovery")
        #expect(recovery?.spoken == "Recovery blocks not counted yet")
    }
}
