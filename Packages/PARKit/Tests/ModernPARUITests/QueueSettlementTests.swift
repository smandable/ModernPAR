import Testing

@testable import ModernPARUI

/// A window gives up its place in the one-by-one queue only once nothing more will start in
/// it — including the post-process decision for a green verify, which can show a destination
/// panel modally while the run's end is already being handled. The rule alone; that a
/// window goes by it is tested in `WindowOpenPlaceTests` (with a real session) and
/// `SetWindowOpenTests` (with a window on screen).
struct QueueSettlementTests {
    @Test func aWindowAtRestReleasesItsPlace() {
        #expect(
            QueueSettlement.mayRelease(
                isBusy: false, awaitingFolderGrant: false, postProcessReady: 0,
                postProcessDecided: 0))
    }

    @Test func aWindowStillDecidingItsPostProcessingKeepsItsPlace() {
        // The verify ended green (generation 1) and the destination panel is up.
        #expect(
            !QueueSettlement.mayRelease(
                isBusy: false, awaitingFolderGrant: false, postProcessReady: 1,
                postProcessDecided: 0))
        // Decided: the panel was cancelled, or nothing matched.
        #expect(
            QueueSettlement.mayRelease(
                isBusy: false, awaitingFolderGrant: false, postProcessReady: 1,
                postProcessDecided: 1))
    }

    @Test func aRunningOrWaitingWindowKeepsItsPlace() {
        #expect(
            !QueueSettlement.mayRelease(
                isBusy: true, awaitingFolderGrant: false, postProcessReady: 1,
                postProcessDecided: 1))
        #expect(
            !QueueSettlement.mayRelease(
                isBusy: false, awaitingFolderGrant: true, postProcessReady: 0,
                postProcessDecided: 0))
    }
}
