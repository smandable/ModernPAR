import Foundation
import ModernPARCore
import Observation

/// A set window's part in opening several things at once: its claim on the set it opens
/// (`OpeningSets`, so further files of that set open no second window) and its place in the
/// one-by-one queue (`MultiOpenQueue`). The window calls in at each point where it opens,
/// takes something over, finishes, or closes; the decisions about when the claim and the
/// place are given up live here, where they can be tested without a window.
@MainActor
@Observable
final class WindowOpenPlace {
    /// The window's identity in `OpeningSets`: its route's id, which a window opened for a
    /// Finder-opened file was claimed under before it appeared.
    let owner: UUID
    private let openingSets: OpeningSets
    private let queue: MultiOpenQueue
    /// The window's place in the one-by-one queue, while it holds one.
    private(set) var ticket: MultiOpenQueue.Ticket?
    /// A Finder-opened URL this window claimed and will open when its turn comes.
    private(set) var waitingURL: URL?
    /// The last post-processing decision (`OperationSession.postProcessReady` generation) the
    /// window has finished making.
    private(set) var postProcessDecided = 0
    /// The window has closed: nothing more is claimed, queued or started for it.
    private(set) var isClosed = false
    /// The window holds a place in the queue and its turn has not come yet: its status line
    /// says it waits for another window.
    private(set) var isWaitingForTurn = false
    /// Work the window started that must not outlive it (a drop being planned).
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []

    init(owner: UUID, openingSets: OpeningSets, queue: MultiOpenQueue) {
        self.owner = owner
        self.openingSets = openingSets
        self.queue = queue
    }

    /// A pristine window takes the first URL of a Finder open. With simultaneous processing it
    /// opens at once; otherwise it waits its turn in the queue, and if something else has been
    /// opened into the window by then (`isFree` false), the URL gets a window of its own
    /// (`handOff`). The set is claimed either way, from now until the window's work on it ends.
    func takeFirstOpen(
        _ url: URL, simultaneous: Bool, isFree: @escaping () -> Bool,
        open: @escaping (URL) -> Void, handOff: @escaping (URL) -> Void
    ) {
        guard !isClosed else { return }
        openingSets.claim(url, owner: owner)
        if simultaneous {
            open(url)
            return
        }
        waitingURL = url
        // Held strongly while queued: closing the window withdraws the place, which drops it.
        enqueue {
            self.waitingURL = nil
            guard isFree() else {
                self.release()
                handOff(url)
                return
            }
            open(url)
        }
    }

    /// Takes a place in the queue; `start` runs when it is this window's turn (at once when
    /// the queue is idle). The place is kept while it waits, so closing or taking over the
    /// window withdraws it. Should the turn come for a place that is gone or closed anyway,
    /// the turn is given up and nothing starts.
    func enqueue(_ start: @escaping () -> Void) {
        guard !isClosed else { return }
        let queue = queue
        isWaitingForTurn = true
        let ticket = queue.enqueue { [weak self] ticket in
            guard let self, !self.isClosed else {
                queue.settle(ticket)
                return
            }
            self.isWaitingForTurn = false
            self.ticket = ticket
            start()
        }
        // The turn may have come, and been given up, before `enqueue` returned.
        if !isClosed, queue.holds(ticket) {
            self.ticket = ticket
        } else {
            isWaitingForTurn = false
        }
    }

    /// The user opened `url` into this window (Open, a drop): any queued run is withdrawn so
    /// it can never fire later and cancel this one, and the window now claims `url`'s set.
    /// Returns a Finder-opened URL that was still waiting for this window, which then needs a
    /// window of its own.
    func takeOver(with url: URL) -> URL? {
        guard !isClosed else { return nil }
        let waiting = waitingURL
        waitingURL = nil
        withdraw()
        openingSets.claim(url, owner: owner)
        return waiting
    }

    /// Gives up the queue place only (no-op without one). Settling an already settled ticket
    /// is harmless by contract.
    func withdraw() {
        isWaitingForTurn = false
        if let ticket {
            queue.settle(ticket)
            self.ticket = nil
        }
    }

    /// Nothing will run for what the window claimed (a failure before the run, the window
    /// closed): the claim and the queue place both go.
    func release() {
        openingSets.release(owner: owner)
        withdraw()
    }

    /// The window closed: its claim and queue place go, work it started is cancelled, and
    /// nothing is claimed or queued for it from now on.
    func close() {
        isClosed = true
        waitingURL = nil
        for task in tasks { task.cancel() }
        tasks = []
        release()
    }

    /// Keeps `task` until the window closes, which cancels it.
    func track(_ task: Task<Void, Never>) {
        guard !isClosed else {
            task.cancel()
            return
        }
        tasks.removeAll { $0.isCancelled }
        tasks.append(task)
    }

    /// The post-processing decision for `generation` is made (destination panel and all).
    func postProcessDecided(_ generation: Int) {
        postProcessDecided = max(postProcessDecided, generation)
    }

    /// Called a runloop tick after a run ended, and after a post-processing decision: gives up
    /// the claim and the queue place once nothing more will start in the window
    /// (`QueueSettlement`). Returns whether it did.
    @discardableResult
    func settleIfDone(after session: OperationSession) -> Bool {
        guard
            QueueSettlement.mayRelease(
                isBusy: session.isBusy, awaitingFolderGrant: session.awaitingFolderGrant,
                postProcessReady: session.postProcessReady,
                postProcessDecided: postProcessDecided)
        else { return false }
        release()
        return true
    }
}

extension WindowOpenPlace {
    /// Holds a window's `WindowOpenPlace`, made on first use: the app model it needs comes
    /// from the environment, which a view's initializer cannot read.
    @MainActor
    final class Slot {
        private var place: WindowOpenPlace?
        /// The owner for a window without a route.
        private let fallbackOwner = UUID()

        func place(
            owner: UUID?, openingSets: OpeningSets, queue: MultiOpenQueue
        ) -> WindowOpenPlace {
            if let place { return place }
            let made = WindowOpenPlace(
                owner: owner ?? fallbackOwner, openingSets: openingSets, queue: queue)
            place = made
            return made
        }
    }
}
