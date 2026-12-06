import Foundation
import Testing

@testable import ModernPARCore
@testable import ModernPARUI

/// "Waiting to start" no longer stands for three situations: an empty window says nothing, a
/// queued window says it waits for another, and a window showing a set that has not been
/// checked says how to check it.
@MainActor
struct IdleStatusTextTests {
    private func text(
        _ status: DocStatus = .waitingToStart, busy: Bool = false, queued: Bool = false,
        document: Bool = false, archive: Bool = false
    ) -> String? {
        IdleStatusText.make(
            docStatus: status, isBusy: busy, isWaitingForTurn: queued, hasDocument: document,
            isArchive: archive)
    }

    @Test func anEmptyWindowSaysNothing() {
        #expect(text() == "")
    }

    @Test func aQueuedWindowSaysItWaitsForAnother() {
        #expect(text(queued: true) == "Waiting for another window to finish…")
        #expect(text(queued: true, document: true) == "Waiting for another window to finish…")
    }

    @Test func aSetNotCheckedYetSaysHowToCheckIt() {
        #expect(text(document: true) == "Not verified yet. Click Verify to check the files.")
        #expect(
            text(document: true, archive: true)
                == "Not extracted yet. Click Extract to extract the archive.")
    }

    @Test func outcomesAndRunsSayTheirOwnStatus() {
        #expect(text(.allFilesOK, document: true) == nil)
        #expect(text(.checking, busy: true, document: true) == nil)
        #expect(text(busy: true, document: true) == nil)
        #expect(DocStatus.waitingToStart.label == "Starting…")
    }

    @Test func aPlaceWaitingInTheQueueSaysSoUntilItsTurnComes() {
        let queue = MultiOpenQueue()
        let busyElsewhere = queue.enqueue { _ in }
        let place = WindowOpenPlace(owner: UUID(), openingSets: OpeningSets(), queue: queue)
        var started = false
        place.enqueue { started = true }
        #expect(place.isWaitingForTurn)
        queue.settle(busyElsewhere)
        #expect(started)
        #expect(!place.isWaitingForTurn)
    }

    @Test func aPlaceWhoseTurnComesAtOnceNeverWaits() {
        let place = WindowOpenPlace(
            owner: UUID(), openingSets: OpeningSets(), queue: MultiOpenQueue())
        place.enqueue {}
        #expect(!place.isWaitingForTurn)
    }

    @Test func aWithdrawnOrClosedPlaceNoLongerWaits() {
        let queue = MultiOpenQueue()
        _ = queue.enqueue { _ in }
        let withdrawn = WindowOpenPlace(owner: UUID(), openingSets: OpeningSets(), queue: queue)
        withdrawn.enqueue {}
        withdrawn.withdraw()
        #expect(!withdrawn.isWaitingForTurn)
        let closed = WindowOpenPlace(owner: UUID(), openingSets: OpeningSets(), queue: queue)
        closed.enqueue {}
        closed.close()
        #expect(!closed.isWaitingForTurn)
    }
}
