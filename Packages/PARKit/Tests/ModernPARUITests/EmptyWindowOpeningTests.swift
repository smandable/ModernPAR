import Foundation
import Testing

@testable import ModernPARCore
@testable import ModernPARUI

/// An empty window says what it accepts and offers Open…, and the File menu's opens go into
/// it rather than beside it.
struct EmptyWindowOpeningTests {
    @Test func thePlaceholderSaysWhatTheWindowAccepts() {
        #expect(
            EmptyWindowPlaceholder.message
                == "Open or drop a PAR2 or PAR1 file, an SFV or MD5 file, an archive, or a folder.")
        #expect(EmptyWindowPlaceholder.title == "Nothing Open")
    }

    @Test func theOpenerHandsOpensToTheWindowWithTheirBookmark() {
        var opened: [(URL, Data?)] = []
        let opener = EmptyWindowOpener(
            open: { opened.append(($0, $1)) }, replace: { _ in Issue.record("replaced") })
        let url = URL(fileURLWithPath: "/Volumes/Downloads/show/show.par2")
        opener.open(url)
        opener.open(url, bookmark: Data([1, 2]))
        #expect(opened.map(\.0) == [url, url])
        #expect(opened.map(\.1) == [nil, Data([1, 2])])
    }

    @Test func aNewSetTakesTheEmptyWindowsPlace() {
        var replacedWith: [SessionRoute] = []
        let opener = EmptyWindowOpener(
            open: { _, _ in Issue.record("opened") }, replace: { replacedWith.append($0) })
        let route = SessionRoute(mode: .createSet, createsPar1: true)
        opener.replace(with: route)
        #expect(replacedWith.map(\.id) == [route.id])
    }
}
