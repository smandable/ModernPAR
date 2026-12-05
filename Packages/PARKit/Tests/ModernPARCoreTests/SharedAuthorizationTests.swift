import Testing

@testable import ModernPARCore

/// Notification permission is asked once at a time, however many windows finish while the
/// first-run prompt is up, and nothing waits on the answer.
@MainActor
struct SharedAuthorizationTests {
    @MainActor
    final class Harness {
        var requests = 0
        var pending: [@MainActor (Bool) -> Void] = []
        var delivered: [String] = []
        lazy var authorization = SharedAuthorization<String>(
            request: { [unowned self] completion in
                self.requests += 1
                self.pending.append(completion)
            },
            deliver: { [unowned self] in self.delivered.append($0) })

        func answer(_ granted: Bool) {
            let completion = pending.removeFirst()
            completion(granted)
        }
    }

    @Test func severalPostsUnderOneUnansweredPromptShareOneRequest() {
        let harness = Harness()
        harness.authorization.submit("verify 1")
        harness.authorization.submit("verify 2")
        harness.authorization.submit("create")
        // Each submit returned at once; one request is in flight.
        #expect(harness.requests == 1)
        #expect(harness.authorization.isRequesting)
        #expect(harness.delivered.isEmpty)
        harness.answer(true)
        #expect(harness.delivered == ["verify 1", "verify 2", "create"])
        #expect(!harness.authorization.isRequesting)
    }

    @Test func aDenialDropsTheWaitingNoticesAndTheNextPostAsksAgain() {
        let harness = Harness()
        harness.authorization.submit("a")
        harness.authorization.submit("b")
        harness.answer(false)
        #expect(harness.delivered.isEmpty)
        #expect(!harness.authorization.isRequesting)
        // Allowed later in System Settings: the next notice asks (the system answers at once)
        // and is delivered; nothing from before comes back.
        harness.authorization.submit("c")
        #expect(harness.requests == 2)
        harness.answer(true)
        #expect(harness.delivered == ["c"])
    }

    @Test func anUnansweredPromptNeverBlocksTheCaller() {
        let harness = Harness()
        for index in 0..<50 { harness.authorization.submit("run \(index)") }
        // Still unanswered: every submit has already returned, one request outstanding.
        #expect(harness.requests == 1)
        #expect(harness.pending.count == 1)
    }
}
