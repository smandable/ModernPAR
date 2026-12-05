import Foundation
import Testing

@testable import ModernPARCore

/// The open-files router behind `OpenFilesBroker`. Each test uses its own router: the shared
/// one is app-global state. (GitHub issues #1, #3)
@MainActor
struct OpenFilesBrokerTests {
    private final class Recorder {
        var opens: [[URL]] = []
        var creates: [[URL]] = []
        var claimant: OpenFilesRouter.Claimant {
            OpenFilesRouter.Claimant(
                open: { self.opens.append($0) }, create: { self.creates.append($0) })
        }
    }

    private let a = URL(fileURLWithPath: "/tmp/a.par2")
    private let b = URL(fileURLWithPath: "/tmp/b.par2")

    /// Finder opens reach the router twice per event: SwiftUI gives the first URL to the set
    /// window's `onOpenURL`, then calls the app delegate's `application(_:open:)` with the
    /// rest — usually an empty list. The empty call must not reach the window's handler.
    @Test func anEmptyDeliveryNeverReachesTheHandler() {
        let router = OpenFilesRouter()
        let window = Recorder()
        _ = router.register(window.claimant)
        router.deliver([])
        router.deliverCreate([])
        #expect(window.opens.isEmpty && window.creates.isEmpty)

        router.deliver([a])
        #expect(window.opens == [[a]])
    }

    @Test func nonFileURLsAreDroppedByTheRouterItself() {
        let router = OpenFilesRouter()
        let window = Recorder()
        _ = router.register(window.claimant)
        let web = URL(string: "https://example.com/a.par2")!
        let scheme = URL(string: "modernpar://open")!
        router.deliver([web, a, scheme])
        router.deliver([web])
        router.deliverCreate([scheme, b])
        #expect(window.opens == [[a]])
        #expect(window.creates == [[b]])
    }

    @Test func requestsBufferUntilAWindowRegistersThenDrainToIt() {
        let router = OpenFilesRouter()
        #expect(!router.hasLiveClaimant)
        router.deliver([a])
        router.deliver([b])
        router.deliverCreate([a])
        router.deliverCreate([b])
        let window = Recorder()
        _ = router.register(window.claimant)
        #expect(router.hasLiveClaimant)
        #expect(window.opens == [[a, b]])
        #expect(window.creates == [[a], [b]])
    }

    /// The stale-handler regression: a window that closed must never receive a request. With
    /// no live window left, requests buffer (so the services' fallback can open a window)
    /// and go to the next window that registers.
    @Test func aClosedWindowNeverReceivesRequests() {
        let router = OpenFilesRouter()
        let closed = Recorder()
        let token = router.register(closed.claimant)
        router.unregister(token)
        #expect(!router.hasLiveClaimant)

        router.deliver([a])
        router.deliverCreate([b])
        #expect(closed.opens.isEmpty && closed.creates.isEmpty)

        let next = Recorder()
        _ = router.register(next.claimant)
        #expect(next.opens == [[a]])
        #expect(next.creates == [[b]])
        #expect(closed.opens.isEmpty && closed.creates.isEmpty)
    }

    @Test func theMostRecentLiveWindowReceivesAndThePreviousOneTakesOverWhenItCloses() {
        let router = OpenFilesRouter()
        let first = Recorder()
        let second = Recorder()
        _ = router.register(first.claimant)
        let secondToken = router.register(second.claimant)
        router.deliver([a])
        #expect(second.opens == [[a]] && first.opens.isEmpty)

        router.unregister(secondToken)
        router.deliver([b])
        #expect(first.opens == [[b]])
        #expect(second.opens == [[a]])
    }

    @Test func unregisteringATokenRemovesOnlyThatRegistration() {
        let router = OpenFilesRouter()
        let window = Recorder()
        let old = router.register(window.claimant)
        router.unregister(old)
        // The same window re-appears with a fresh registration; a late removal of the old
        // token must not take it away.
        let current = router.register(window.claimant)
        router.unregister(old)
        #expect(router.hasLiveClaimant)
        router.deliver([a])
        #expect(window.opens == [[a]])
        router.unregister(current)
        #expect(!router.hasLiveClaimant)
    }
}
