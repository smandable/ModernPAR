import Foundation

/// One notification-permission request in flight at a time, shared by every caller. Items
/// submitted while it is unanswered (several windows finishing under the first-run prompt)
/// wait for that one answer, then are all delivered — or all dropped when it is denied. The
/// next submission after an answer asks again, which costs nothing once the user has
/// answered (the system remembers) and follows a later change in System Settings.
///
/// `submit` never blocks or waits: a caller's own completion path carries on at once
/// whatever the permission state.
@MainActor
public final class SharedAuthorization<Item> {
    /// Starts the system request; the UI layer calls the completion on the main actor.
    public typealias Request = (
        _ completion: @escaping @MainActor (_ granted: Bool) -> Void
    ) -> Void

    private let request: Request
    private let deliver: (Item) -> Void
    private var waiting: [Item] = []
    public private(set) var isRequesting = false

    public init(request: @escaping Request, deliver: @escaping (Item) -> Void) {
        self.request = request
        self.deliver = deliver
    }

    public func submit(_ item: Item) {
        waiting.append(item)
        guard !isRequesting else { return }
        isRequesting = true
        request { [weak self] granted in self?.answered(granted) }
    }

    private func answered(_ granted: Bool) {
        let batch = waiting
        waiting = []
        isRequesting = false
        guard granted else { return }
        for item in batch { deliver(item) }
    }
}
