import Foundation
import Testing

@testable import ModernPARCore

/// A window gives back the security scopes it started for its route when it goes away — once
/// nothing it started still runs. (v1.3)
@MainActor
struct WindowScopesTests {
    static let fixtures = Bundle.module.url(forResource: "Fixtures", withExtension: nil)!

    private final class Stops {
        var urls: [URL] = []
    }

    @Test func heldScopesAreStoppedOnceAndOnlyTheStartedOnes() {
        let stops = Stops()
        let scopes = WindowScopes { stops.urls.append($0) }
        let folder = URL(fileURLWithPath: "/virtual/folder")
        let notOurs = URL(fileURLWithPath: "/virtual/already-scoped")
        scopes.hold(folder, didStart: true)
        scopes.hold(notOurs, didStart: false)
        #expect(scopes.count == 1)
        scopes.releaseAll()
        scopes.releaseAll()
        #expect(stops.urls == [folder])
        #expect(scopes.count == 0)
    }

    @Test func anIdleWindowGivesItsScopesBackAtOnce() async {
        let stops = Stops()
        let scopes = WindowScopes { stops.urls.append($0) }
        scopes.hold(URL(fileURLWithPath: "/virtual/a"), didStart: true)
        await scopes.release(after: OperationSession())
        #expect(stops.urls.count == 1)
    }

    @Test func aBusyWindowGivesItsScopesBackWhenItsRunEnds() async {
        let stops = Stops()
        let scopes = WindowScopes { stops.urls.append($0) }
        scopes.hold(URL(fileURLWithPath: "/virtual/a"), didStart: true)
        let session = OperationSession()
        session.open(Self.fixtures.appendingPathComponent("par2cmdline/set.par2"))
        #expect(session.isBusy)
        let release = Task { await scopes.release(after: session) }
        // Still parsing: nothing given back yet (the release waits on the main actor).
        #expect(stops.urls.isEmpty || !session.isBusy)
        await release.value
        #expect(!session.isBusy)
        #expect(stops.urls.count == 1)
    }
}
