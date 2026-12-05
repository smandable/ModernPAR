import Foundation
import ModernPARCore
import Testing

@testable import Par2Kit

/// Engine output can carry names the parser never chose — a crafted description name or a
/// folder name with line breaks splits into arbitrary lines — so no line may stop the
/// process. These run in-process: a trap here takes the whole test run down.
struct ParserTotalityTests {

    private func consume(_ line: String) -> [EngineEvent] {
        var parser = TurboOutputParser(
            fileIDsByName: ["a.bin": UUID()], blockCounts: [:], repairsAutomatically: false)
        return parser.consume(line, isError: false)
    }

    /// The line was only logged: no status, count, or verdict came from it.
    private func onlyLogged(_ line: String) -> Bool {
        let events = consume(line)
        guard events.count == 1, case .logLine(let logged) = events[0] else { return false }
        return logged == line
    }

    /// A line that is only the `Target:` prefix and a delimiter is ignored.
    @Test func aTargetLineWithNoNameIsIgnored() {
        #expect(onlyLogged("Target: \" - z"))
    }

    /// A line that is only a `File:` or `Target:` prefix and the closing quote is ignored.
    @Test func aFileLineWithNoNameIsIgnored() {
        #expect(onlyLogged("File: \"."))
        #expect(onlyLogged("Target: \"."))
    }

    /// Every short line built from the fragments the parser splits on, with names that are
    /// empty, roster names, or the fragments themselves.
    @Test func noLineBuiltFromTheParsersOwnFragmentsTraps() {
        let heads = ["Target: \"", "File: \"", "/", "You have ", "You need ", ""]
        let pieces = [
            "", "\"", ".", "\".", "\" - ", " - ", "a.bin", "found", "missing", "damaged",
            " is a match for \"", " is a perfect match for ", "\" - is a match for \"",
            " of ", "7", " data blocks", " data blocks.", " data blocks from \"",
            ", found ", "found 3 of 7 data blocks from \"", " out of ", " data blocks available.",
            "no data found.", "%", "Repairing: ", "\u{0}", "\r",
        ]
        var parser = TurboOutputParser(
            fileIDsByName: ["a.bin": UUID(), "": UUID(), "\"": UUID()],
            blockCounts: [:], repairsAutomatically: true)
        var lines = 0
        for head in heads {
            for first in pieces {
                for second in pieces {
                    for third in pieces {
                        _ = parser.consume(head + first + second + third, isError: false)
                        lines += 1
                    }
                }
            }
        }
        #expect(lines == heads.count * pieces.count * pieces.count * pieces.count)
    }
}
