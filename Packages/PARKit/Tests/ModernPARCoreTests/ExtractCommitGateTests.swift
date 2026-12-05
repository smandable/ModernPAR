import Foundation
import Testing

@testable import ModernPARCore

/// The extraction point of no return: Cancel and commit are one decision, made once.
struct ExtractCommitGateTests {

    @Test func aCancelBeforeTheCommitWins() {
        let gate = ExtractCommitGate()
        #expect(gate.cancel())
        #expect(!gate.commit())
        #expect(gate.isCancelled)
        #expect(gate.cancel(), "cancelling again still reads as cancelled")
    }

    @Test func aCancelAfterTheCommitLoses() {
        let gate = ExtractCommitGate()
        #expect(gate.commit())
        #expect(!gate.cancel())
        #expect(!gate.isCancelled)
        #expect(gate.commit(), "committing again still reads as committed")
    }

    @Test func theTestHoldSeesBothMomentsOfASuccessfulCommit() {
        final class Moments: @unchecked Sendable {
            let lock = NSLock()
            var seen: [ExtractCommitGate.Moment] = []
        }
        let moments = Moments()
        let gate = ExtractCommitGate { moment in
            moments.lock.withLock { moments.seen.append(moment) }
        }
        #expect(gate.commit())
        #expect(moments.seen == [.aboutToCommit, .committed])

        let refused = ExtractCommitGate { moment in
            moments.lock.withLock { moments.seen.append(moment) }
        }
        moments.seen.removeAll()
        refused.cancel()
        #expect(!refused.commit())
        #expect(moments.seen == [.aboutToCommit])
    }

    @Test func racingCancelAndCommitAlwaysAgreeOnOneWinner() {
        final class Outcome: @unchecked Sendable {
            var cancelWon = false
            var committed = false
        }
        for _ in 0..<5_000 {
            let gate = ExtractCommitGate()
            let outcome = Outcome()
            DispatchQueue.concurrentPerform(iterations: 2) { side in
                if side == 0 {
                    outcome.cancelWon = gate.cancel()
                } else {
                    outcome.committed = gate.commit()
                }
            }
            // concurrentPerform returns after both sides finished (a full barrier).
            #expect(outcome.cancelWon != outcome.committed)
            #expect(gate.isCancelled == outcome.cancelWon)
        }
    }
}
