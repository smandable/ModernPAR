import Foundation
import Testing

@testable import ModernPARCore
@testable import ModernPARUI

/// A window's claim on the set it opens and its place in the one-by-one queue: when each is
/// taken and when each is given up.
@MainActor
struct WindowOpenPlaceTests {
    private let folder = URL(fileURLWithPath: "/Volumes/Downloads/show", isDirectory: true)
    private func file(_ name: String) -> URL { folder.appendingPathComponent(name) }

    private func place(
        _ sets: OpeningSets, _ queue: MultiOpenQueue = MultiOpenQueue()
    ) -> WindowOpenPlace {
        WindowOpenPlace(owner: UUID(), openingSets: sets, queue: queue)
    }

    /// Simultaneous processing: the window opens the set at once and keeps its claim while
    /// it works, so the rest of the set's files open no second window.
    @Test func aSimultaneousFirstOpenKeepsItsClaim() {
        let sets = OpeningSets()
        let window = place(sets)
        var opened: [URL] = []
        window.takeFirstOpen(
            file("show.par2"), simultaneous: true, isFree: { true },
            open: { opened.append($0) }, handOff: { _ in Issue.record("handed off") })
        #expect(opened == [file("show.par2")])
        #expect(sets.admit([file("show.vol00+01.par2")]).isEmpty)
    }

    /// One by one: the claim holds while the window waits its turn and while it runs.
    @Test func aQueuedFirstOpenKeepsItsClaimUntilItsTurnAndAfter() {
        let sets = OpeningSets()
        let queue = MultiOpenQueue()
        let busyElsewhere = queue.enqueue { _ in }
        let window = place(sets, queue)
        var opened: [URL] = []
        window.takeFirstOpen(
            file("show.par2"), simultaneous: false, isFree: { true },
            open: { opened.append($0) }, handOff: { _ in })
        #expect(opened.isEmpty)
        #expect(window.waitingURL == file("show.par2"))
        #expect(sets.admit([file("show.vol00+01.par2")]).isEmpty)
        queue.settle(busyElsewhere)
        #expect(opened == [file("show.par2")])
        #expect(window.waitingURL == nil)
        #expect(sets.admit([file("show.vol00+01.par2")]).isEmpty)
    }

    /// Something else was opened into the window while it waited: the claimed URL gets a
    /// window of its own, and this window's claim and queue place go.
    @Test func aWindowFilledWhileWaitingHandsTheURLOn() {
        let sets = OpeningSets()
        let queue = MultiOpenQueue()
        let busyElsewhere = queue.enqueue { _ in }
        let window = place(sets, queue)
        var handedOff: [URL] = []
        window.takeFirstOpen(
            file("show.par2"), simultaneous: false, isFree: { false },
            open: { _ in Issue.record("opened into a filled window") },
            handOff: { handedOff.append($0) })
        queue.settle(busyElsewhere)
        #expect(handedOff == [file("show.par2")])
        #expect(window.ticket == nil)
        var next = false
        queue.enqueue { _ in next = true }
        #expect(next, "the queue moved on")
    }

    /// The user opens something into the window: the queued run is withdrawn, the waiting
    /// URL comes back to be opened elsewhere, and the window claims what it now opens.
    @Test func takingOverWithdrawsTheTurnAndClaimsTheNewSet() {
        let sets = OpeningSets()
        let queue = MultiOpenQueue()
        let busyElsewhere = queue.enqueue { _ in }
        let window = place(sets, queue)
        window.takeFirstOpen(
            file("show.par2"), simultaneous: false, isFree: { true },
            open: { _ in Issue.record("a withdrawn turn fired") }, handOff: { _ in })
        let waiting = window.takeOver(with: file("other.par2"))
        #expect(waiting == file("show.par2"))
        #expect(window.ticket == nil)
        #expect(sets.admit([file("other.vol00+01.par2")]).isEmpty)
        #expect(sets.admit([file("show.par2")]) == [file("show.par2")])
        queue.settle(busyElsewhere)
    }

    @Test func releasingGivesUpTheClaimAndThePlace() {
        let sets = OpeningSets()
        let queue = MultiOpenQueue()
        let window = place(sets, queue)
        window.takeFirstOpen(
            file("show.par2"), simultaneous: false, isFree: { true }, open: { _ in },
            handOff: { _ in })
        #expect(window.ticket != nil)
        window.release()
        #expect(window.ticket == nil)
        #expect(sets.admit([file("show.par2")]) == [file("show.par2")])
    }

    // MARK: Settling after a run

    /// A real session ends a green verify: the window keeps its claim and place until its
    /// post-processing decision is made, then gives both up and the next window starts.
    @Test func aGreenVerifySettlesOnlyOnceItsPostProcessingIsDecided() {
        let sets = OpeningSets()
        let queue = MultiOpenQueue()
        let window = place(sets, queue)
        let session = OperationSession()
        defer { session.cancel() }
        window.takeFirstOpen(
            file("show.par2"), simultaneous: false, isFree: { true },
            open: { _ in
                session.start(SessionRoute(mode: .verifyRepair), engine: SilentEngine())
            }, handOff: { _ in })
        var nextStarted = false
        queue.enqueue { _ in nextStarted = true }

        #expect(!window.settleIfDone(after: session), "still running")
        session.apply([.docStatusChanged(.allFilesOK), .finished(.success(OperationSummary()))])
        #expect(session.postProcessReady == 1)
        #expect(!window.settleIfDone(after: session), "the post-processing decision is open")
        #expect(!nextStarted)
        #expect(sets.admit([file("show.par2")]).isEmpty)

        window.postProcessDecided(session.postProcessReady)
        #expect(window.settleIfDone(after: session))
        #expect(nextStarted)
        #expect(sets.admit([file("show.par2")]) == [file("show.par2")])
    }

    /// A window whose session has nothing running and nothing pending settles at once.
    @Test func aWindowAtRestSettles() {
        let window = place(OpeningSets())
        #expect(window.settleIfDone(after: OperationSession()))
    }

    // MARK: A closed window, and a place that is gone

    /// A closed window claims, queues and starts nothing, and work it started is cancelled.
    @Test func aClosedWindowTakesNothingMore() async {
        let sets = OpeningSets()
        let queue = MultiOpenQueue()
        let window = place(sets, queue)
        let work = Task { @MainActor in
            while !Task.isCancelled { await Task.yield() }
        }
        window.track(work)
        window.close()
        await work.value
        #expect(work.isCancelled)

        window.takeFirstOpen(
            file("show.par2"), simultaneous: true, isFree: { true },
            open: { _ in Issue.record("opened for a closed window") }, handOff: { _ in })
        #expect(window.takeOver(with: file("other.par2")) == nil)
        window.enqueue { Issue.record("started for a closed window") }
        #expect(window.ticket == nil)
        #expect(sets.admit([file("show.par2"), file("other.par2")]).count == 2)
        var next = false
        queue.enqueue { _ in next = true }
        #expect(next, "the closed window holds no place")
    }

    /// The window closes while its turn waits: the turn is withdrawn and the next one starts.
    @Test func closingWhileQueuedLetsTheNextStart() {
        let queue = MultiOpenQueue()
        let busyElsewhere = queue.enqueue { _ in }
        let window = place(OpeningSets(), queue)
        window.enqueue { Issue.record("started after its window closed") }
        var next = false
        queue.enqueue { _ in next = true }
        window.close()
        queue.settle(busyElsewhere)
        #expect(next)
    }

    /// A place that is gone by the time its turn comes gives the turn up: nothing starts, and
    /// the queue moves on.
    @Test func aTurnForAPlaceThatIsGoneIsGivenUp() {
        let queue = MultiOpenQueue()
        let busyElsewhere = queue.enqueue { _ in }
        var started = false
        do {
            let window = WindowOpenPlace(owner: UUID(), openingSets: OpeningSets(), queue: queue)
            window.enqueue { started = true }
        }
        var next = false
        queue.enqueue { _ in next = true }
        queue.settle(busyElsewhere)
        #expect(!started)
        #expect(next)
    }

    /// A turn that starts at once and finishes at once leaves no settled ticket behind.
    @Test func aTurnSettledAtOnceIsNotKept() {
        let queue = MultiOpenQueue()
        let window = place(OpeningSets(), queue)
        window.enqueue { window.withdraw() }
        #expect(window.ticket == nil)
    }
}
