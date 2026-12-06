import Foundation
import Testing

@testable import ModernPARCore

/// Overlapping open actions (v1.3): each waits for the one before it, a set opens once
/// across them, and a planned open goes through the window that is live when it is applied.
/// Planners are gated by hand, never by a clock.
@MainActor
struct FolderOpenSequencerTests {
    /// Holds a planner until the test releases it.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        private var opened = false

        func wait() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if opened {
                    lock.unlock()
                    continuation.resume()
                } else {
                    self.continuation = continuation
                    lock.unlock()
                }
            }
        }

        func open() {
            lock.lock()
            opened = true
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume()
        }
    }

    private struct Applied: Equatable {
        let label: String
        let sets: [String]
        let plain: [String]
        let turn: FolderOpenSequencer.Turn
    }

    private let root = URL(fileURLWithPath: "/Volumes/Archive", isDirectory: true)
    private func url(_ name: String) -> URL { root.appendingPathComponent(name) }

    private func plan(sets: [String], plain: [String] = []) -> FolderOpenPlan {
        var plan = FolderOpenPlan()
        plan.sets = sets.map { .init(folder: root, anchor: url($0)) }
        plan.plainOpens = plain.map(url)
        return plan
    }

    private func names(_ urls: [URL]) -> [String] { urls.map(\.lastPathComponent) }

    /// The second action's scan finishes first, but it is applied second, and the set both
    /// actions hold opens only in the first.
    @Test func aSecondActionWaitsForTheFirstAndASharedSetOpensOnce() async {
        let sequencer = FolderOpenSequencer()
        let gate = Gate()
        var applied: [Applied] = []
        let first = plan(sets: ["Shared.par2", "One.par2"], plain: ["Empty"])
        let second = plan(
            sets: ["Shared.par2", "Two.par2"], plain: ["Empty", "Shared.vol01+02.par2"])
        func apply(_ label: String) -> FolderOpenSequencer.Apply {
            { plan, turn in
                applied.append(
                    Applied(
                        label: label, sets: self.names(plan.sets.map(\.anchor)),
                        plain: self.names(plan.plainOpens), turn: turn))
                return true
            }
        }

        let a = sequencer.enqueue(
            [root],
            plan: { _ in
                await gate.wait()
                return first
            }, apply: apply("first"))
        let b = sequencer.enqueue([root], plan: { _ in second }, apply: apply("second"))
        #expect(!sequencer.isIdle)
        gate.open()
        await a.value
        await b.value

        #expect(
            applied == [
                Applied(
                    label: "first", sets: ["Shared.par2", "One.par2"], plain: ["Empty"],
                    turn: .init(isLast: false, earlierOpenedSets: false)),
                Applied(
                    label: "second", sets: ["Two.par2"], plain: [],
                    turn: .init(isLast: true, earlierOpenedSets: true)),
            ])
        #expect(sequencer.isIdle)
    }

    /// A set the user chose not to open is asked about again by the next action.
    @Test func aDeclinedSetIsNotLeftOutOfTheNextAction() async {
        let sequencer = FolderOpenSequencer()
        var seen: [[String]] = []
        var answers = [false, true]
        let both = plan(sets: ["Shared.par2"])
        sequencer.enqueue(
            [root], plan: { _ in both },
            apply: { plan, _ in
                seen.append(self.names(plan.sets.map(\.anchor)))
                return answers.removeFirst()
            })
        let last = sequencer.enqueue(
            [root], plan: { _ in both },
            apply: { plan, turn in
                seen.append(self.names(plan.sets.map(\.anchor)))
                #expect(turn == .init(isLast: true, earlierOpenedSets: false))
                return answers.removeFirst()
            })
        await last.value
        #expect(seen == [["Shared.par2"], ["Shared.par2"]])
    }

    /// Once the queue drains the burst is over: opening the same folder again opens its sets.
    @Test func aLaterActionAfterTheQueueDrainsOpensTheSetAgain() async {
        let sequencer = FolderOpenSequencer()
        var seen: [[String]] = []
        let one = plan(sets: ["Shared.par2"])
        await sequencer.enqueue(
            [root], plan: { _ in one },
            apply: { plan, _ in
                seen.append(self.names(plan.sets.map(\.anchor)))
                return true
            }
        ).value
        #expect(sequencer.isIdle)
        await sequencer.enqueue(
            [root], plan: { _ in one },
            apply: { plan, turn in
                seen.append(self.names(plan.sets.map(\.anchor)))
                #expect(turn == .init(isLast: true, earlierOpenedSets: false))
                return true
            }
        ).value
        #expect(seen == [["Shared.par2"], ["Shared.par2"]])
    }

    // MARK: - Applying through the live window

    private final class Window {
        var plans: [FolderOpenPlan] = []
        var claimant: OpenFilesRouter.Claimant {
            OpenFilesRouter.Claimant(
                open: { _ in }, create: { _ in },
                openPlan: { plan, _ in
                    self.plans.append(plan)
                    return true
                })
        }
    }

    /// The window that received the action closed while the scan ran: the plan goes to the
    /// window live when it is applied.
    @Test func aPlanGoesToTheWindowLiveWhenItIsApplied() async {
        let router = OpenFilesRouter()
        let received = Window()
        let other = Window()
        _ = router.register(other.claimant)
        let token = router.register(received.claimant)
        router.unregister(token)

        let current = await router.currentClaimant()
        let turn = FolderOpenSequencer.Turn(isLast: true, earlierOpenedSets: false)
        _ = current.openPlan(plan(sets: ["One.par2"]), turn)
        #expect(received.plans.isEmpty)
        #expect(other.plans.count == 1)
    }

    /// With no window live, the plan waits for the next one to register.
    @Test func withNoWindowLiveAPlanWaitsForTheNextWindow() async {
        let router = OpenFilesRouter()
        let sequencer = FolderOpenSequencer()
        let window = Window()
        let one = plan(sets: ["One.par2"])
        let action = sequencer.enqueue(
            [root], plan: { _ in one },
            apply: { plan, turn in await router.currentClaimant().openPlan(plan, turn) })
        await Task.yield()
        #expect(window.plans.isEmpty)
        _ = router.register(window.claimant)
        await action.value
        #expect(window.plans.count == 1)
    }
}
