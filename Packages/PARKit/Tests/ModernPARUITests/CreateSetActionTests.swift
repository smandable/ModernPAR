import Testing

@testable import ModernPARUI

/// Operation ▸ Create Set and the create window's Create button: one action, available only
/// while the window is idle and can create.
struct CreateSetActionTests {
    @Test func itIsAvailableWhenTheWindowIsIdleAndCanCreate() {
        var runs = 0
        let action = CreateSetAction(isBusy: false, canCreate: true) { runs += 1 }
        #expect(action.isEnabled)
        action.perform()
        #expect(runs == 1)
    }

    @Test func itIsUnavailableWithoutAValidSet() {
        var runs = 0
        let action = CreateSetAction(isBusy: false, canCreate: false) { runs += 1 }
        #expect(!action.isEnabled)
        action.perform()
        #expect(runs == 0)
    }

    @Test func itIsUnavailableWhileTheWindowIsBusy() {
        var runs = 0
        let action = CreateSetAction(isBusy: true, canCreate: true) { runs += 1 }
        #expect(!action.isEnabled)
        action.perform()
        #expect(runs == 0)
    }
}
