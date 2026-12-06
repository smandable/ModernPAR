import Foundation
import Testing

@testable import ModernPARCore

/// The post-processing rule model: deterministic top-to-bottom matching, first match wins,
/// one rule fires per set. (doc-01 §4; ROADMAP Phase 5 exit criterion)
struct PostProcessRulesTests {

    @Test func globMatchingIsCaseInsensitive() {
        let rule = PostProcessRule(name: "Unrar", pattern: "*.rar", action: .builtInUnrar)
        #expect(rule.matches("archive.rar"))
        #expect(rule.matches("ARCHIVE.RAR"))
        #expect(rule.matches("set.part01.rar"))
        #expect(!rule.matches("archive.r00"))
        #expect(!rule.matches("archive.zip"))
        #expect(!rule.matches("rar"))
    }

    @Test func globSupportsQuestionMarkAndClasses() {
        let rule = PostProcessRule(name: "Vols", pattern: "*.r0?", action: .builtInUnrar)
        #expect(rule.matches("a.r00"))
        #expect(rule.matches("a.r01"))
        #expect(!rule.matches("a.r10"))
    }

    @Test func standardRulesAreZipThenPinnedUnrarLast() {
        let rules = PostProcessRules.standard
        // The zip and 7z rules are user rules; the built-in Unrar rule is pinned last and not
        // stored (doc-01 §4.2 "always last, cannot be edited/deleted"). This reconciles the
        // Phase 5 rar-first divergence back to the original's ordering.
        #expect(rules.rules.map(\.action) == [.builtInUnzip, .builtIn7z, .builtIn7z])
        #expect(
            rules.allRules.map(\.action) == [.builtInUnzip, .builtIn7z, .builtIn7z, .builtInUnrar])
        #expect(rules.allRules.last?.id == PostProcessRules.builtInUnrarID)

        // A user rule outranks the pinned Unrar rule when both match (the original's order).
        let both = rules.firstMatch(in: ["data.zip", "data.rar"])
        #expect(both?.rule.action == .builtInUnzip)
        #expect(both?.filename == "data.zip")

        // A rar-only set still reaches the pinned rule.
        let rarOnly = rules.firstMatch(in: ["readme.txt", "data.rar"])
        #expect(rarOnly?.rule.action == .builtInUnrar)
        #expect(rarOnly?.filename == "data.rar")

        #expect(rules.firstMatch(in: ["readme.txt", "video.mkv"]) == nil)
        #expect(rules.firstMatch(in: []) == nil)
    }

    @Test func pinnedUnrarRuleIsAlwaysLastAndImmutable() {
        var rules = PostProcessRules.standard
        let pinned = PostProcessRules.builtInUnrarID

        // The pinned rule is not editable, deletable, or movable — every operation is a no-op.
        #expect(!rules.canEdit(pinned))
        rules.delete(pinned)
        rules.moveUp(pinned)
        rules.moveDown(pinned)
        #expect(rules.allRules.last?.id == pinned)

        // Even after every user rule is deleted, the pinned rule still matches.
        for rule in rules.rules { rules.delete(rule.id) }
        #expect(rules.rules.isEmpty)
        #expect(rules.firstMatch(in: ["a.rar"])?.rule.action == .builtInUnrar)
    }

    @Test func userRulesOutrankThePinnedRuleInListOrder() {
        var rules = PostProcessRules.standard
        // A user rule can target the built-in Unrar engine for OTHER patterns (e.g. comics).
        rules.upsert(PostProcessRule(name: "Comics", pattern: "*.cbr", action: .builtInUnrar))
        rules.upsert(
            PostProcessRule(
                name: "Player", pattern: "*.mkv",
                action: .openWithApp(appPath: "/Applications/IINA.app", appName: "IINA")))
        let match = rules.firstMatch(in: ["movie.mkv", "comic.cbr"])
        // List order decides: Comics sits above Player (upsert appends).
        #expect(match?.rule.name == "Comics")
    }

    @Test func editorOperationsReorderDeleteAndUpsert() {
        var rules = PostProcessRules(rules: [
            PostProcessRule(name: "A", pattern: "*.a", action: .openInFinder),
            PostProcessRule(name: "B", pattern: "*.b", action: .openInFinder),
            PostProcessRule(name: "C", pattern: "*.c", action: .openInFinder),
        ])
        let a = rules.rules[0].id
        let b = rules.rules[1].id
        let c = rules.rules[2].id

        rules.moveUp(b)
        #expect(rules.rules.map(\.id) == [b, a, c])
        rules.moveUp(b)  // already first — no-op
        #expect(rules.rules.map(\.id) == [b, a, c])
        rules.moveDown(c)  // already last — no-op
        #expect(rules.rules.map(\.id) == [b, a, c])
        rules.moveDown(b)
        #expect(rules.rules.map(\.id) == [a, b, c])

        rules.delete(b)
        #expect(rules.rules.map(\.id) == [a, c])

        // Upsert replaces in place by id, preserving position.
        var modified = rules.rules[0]
        modified.pattern = "*.changed"
        rules.upsert(modified)
        #expect(rules.rules.map(\.id) == [a, c])
        #expect(rules.rules[0].pattern == "*.changed")
    }

    /// A drag in the editor: offsets count the pinned rule shown last, which never moves and
    /// stays below every rule dropped near it. Same semantics as SwiftUI's `onMove`.
    @Test func draggingReordersAndNeverPassesThePinnedRule() {
        var rules = PostProcessRules(rules: [
            PostProcessRule(name: "A", pattern: "*.a", action: .openInFinder),
            PostProcessRule(name: "B", pattern: "*.b", action: .openInFinder),
            PostProcessRule(name: "C", pattern: "*.c", action: .openInFinder),
        ])
        let a = rules.rules[0].id
        let b = rules.rules[1].id
        let c = rules.rules[2].id
        let pinned = rules.allRules.count - 1
        #expect(rules.allRules[pinned].id == PostProcessRules.builtInUnrarID)

        // A to the end of the user's rules (dropped just above the pinned row).
        rules.move(fromOffsets: [0], toOffset: 3)
        #expect(rules.rules.map(\.id) == [b, c, a])
        // C to the top.
        rules.move(fromOffsets: [1], toOffset: 0)
        #expect(rules.rules.map(\.id) == [c, b, a])
        // Dropped below the pinned row: lands just above it.
        rules.move(fromOffsets: [0], toOffset: pinned + 1)
        #expect(rules.rules.map(\.id) == [b, a, c])
        // Two rules at once keep their order.
        rules.move(fromOffsets: [1, 2], toOffset: 0)
        #expect(rules.rules.map(\.id) == [a, c, b])
        // Dragging the pinned row does nothing.
        rules.move(fromOffsets: [pinned], toOffset: 0)
        #expect(rules.rules.map(\.id) == [a, c, b])
        #expect(rules.allRules.last?.id == PostProcessRules.builtInUnrarID)
        // A drop onto its own place does nothing.
        rules.move(fromOffsets: [1], toOffset: 2)
        #expect(rules.rules.map(\.id) == [a, c, b])
    }

    @Test func firstMatchHonorsRosterOrderWithinARule() {
        let rules = PostProcessRules.standard
        let match = rules.firstMatch(in: ["b.part02.rar", "a.part01.rar"])
        // Roster order, not alphabetical — the extractor normalizes volumes itself.
        #expect(match?.filename == "b.part02.rar")
    }

    @Test func openWithAppActionRoundTripsThroughCodable() throws {
        let rules = PostProcessRules(rules: [
            PostProcessRule(
                name: "Player", pattern: "*.mkv",
                action: .openWithApp(appPath: "/Applications/IINA.app", appName: "IINA")),
            PostProcessRule(name: "Reveal", pattern: "*.iso", action: .openInFinder),
        ])
        let data = try JSONEncoder().encode(rules)
        let decoded = try JSONDecoder().decode(PostProcessRules.self, from: data)
        #expect(decoded == rules)
        #expect(
            decoded.rules.first?.action
                == .openWithApp(appPath: "/Applications/IINA.app", appName: "IINA"))
    }

    @Test func globNeverSpansASlash() {
        // FNM_PATHNAME: a roster name with traversal components must not match "*.zip" and
        // drive extraction outside the set's folder. (Phase 5 review)
        let rule = PostProcessRule(name: "Unzip", pattern: "*.zip", action: .builtInUnzip)
        #expect(!rule.matches("../evil.zip"))
        #expect(!rule.matches("sub/evil.zip"))
        #expect(rule.matches("evil.zip"))
    }

    @Test func rulesRoundTripThroughCodable() throws {
        let original = PostProcessRules.standard
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(PostProcessRules.self, from: data)
        #expect(decoded == original)
    }

    @Test func theRuleMatchesTheShownNameButHandsOverTheVerifiedFile() throws {
        // A set whose Unicode name ("alias.rar") differs from the name the engine verified:
        // the pattern sees what the list shows, the extractor gets the verified file.
        let rows = [
            FileEntry(name: "readme.txt", status: .ok),
            FileEntry(name: "alias.rar", status: .ok, diskName: "real.rar"),
        ]
        let match = try #require(PostProcessRules.standard.firstMatch(inRows: rows))
        #expect(match.rule.action == .builtInUnrar)
        #expect(match.file.name == "alias.rar")
        #expect(PostProcessRules.payloadName(for: match.file) == "real.rar")
        // A plain row hands over its own name.
        #expect(PostProcessRules.payloadName(for: FileEntry(name: "data.zip")) == "data.zip")
    }

    @Test func anOpenRuleMustMatchTheFileOnDiskToo() throws {
        let open = PostProcessRule(name: "Notes", pattern: "*.txt", action: .openInFinder)
        let app = PostProcessRule(
            name: "Editor", pattern: "*.txt",
            action: .openWithApp(appPath: "/Applications/Editor.app", appName: "Editor"))
        let otherOnDisk = FileEntry(name: "notes.txt", status: .ok, diskName: "notes.pdf")
        for rule in [open, app] {
            let rules = PostProcessRules(rules: [rule])
            // Listed as .txt, stored under another extension: an Open rule does not fire.
            #expect(rules.firstMatch(inRows: [otherOnDisk]) == nil)
            // A later row whose file really is a .txt still matches.
            let plain = FileEntry(name: "todo.txt", status: .ok, diskName: "todo.txt")
            let match = try #require(rules.firstMatch(inRows: [otherOnDisk, plain]))
            #expect(match.file.name == "todo.txt")
        }
        // A differently spelled name with the same extension still opens.
        let respelled = FileEntry(name: "Café.txt", status: .ok, diskName: "Cafe.txt")
        #expect(PostProcessRules(rules: [open]).firstMatch(inRows: [respelled]) != nil)
    }

    @Test func aMemberInASubfolderIsMatchedByItsFileName() throws {
        let rows = [
            FileEntry(name: "CD1/readme.txt", status: .ok),
            FileEntry(name: "CD1/movie.part1.rar", status: .ok),
        ]
        let match = try #require(PostProcessRules.standard.firstMatch(inRows: rows))
        #expect(match.rule.action == .builtInUnrar)
        #expect(PostProcessRules.payloadName(for: match.file) == "CD1/movie.part1.rar")
    }

    /// A `/` followed by a combining mark still ends the folder part of a member's name.
    @Test func aRuleSeesTheFileNameAfterEverySlash() throws {
        let rule = PostProcessRule(
            name: "Exact", pattern: "\u{301}x.rar", action: .builtInUnrar)
        let row = FileEntry(name: "d/\u{301}x.rar", status: .ok)
        let match = try #require(PostProcessRules(rules: [rule]).firstMatch(inRows: [row]))
        #expect(PostProcessRules.payloadName(for: match.file) == "d/\u{301}x.rar")
    }

    @Test func anUnsafeOnDiskNameIsRefusedEvenUnderASafeShownName() {
        for disk in [
            "%2E%2E/real.rar", ".hidden.rar", "", "sub/.hidden.rar", "a//b.rar", "sub/../x.rar",
            "%2Fetc/x.rar", "sub/", "./x.rar", "a//\u{301}b.rar", "%2F\u{301}x.rar",
            "sub/../\u{301}x.rar",
        ] {
            let file = FileEntry(name: "safe.rar", status: .ok, diskName: disk)
            #expect(PostProcessRules.payloadName(for: file) == nil, "\(disk)")
        }
    }
}
