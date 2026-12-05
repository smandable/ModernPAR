import Foundation
import Testing

@testable import ModernPARCore

/// Finder opens reach the broker twice per event: SwiftUI gives the first URL to the set
/// window's `onOpenURL`, then calls the app delegate's `application(_:open:)` with the rest —
/// usually an empty list. The empty call must not reach the window's handler, which would
/// otherwise treat it as an open. (GitHub issue #3)
@MainActor
struct OpenFilesBrokerTests {
    @Test func anEmptyDeliveryNeverReachesTheHandler() {
        var deliveries: [[URL]] = []
        OpenFilesBroker.installHandler { deliveries.append($0) }
        OpenFilesBroker.deliver([])
        #expect(deliveries.isEmpty)

        let url = URL(fileURLWithPath: "/tmp/set.par2")
        OpenFilesBroker.deliver([url])
        #expect(deliveries == [[url]])
    }
}
