import Foundation
import Testing

@testable import ModernPARCore

/// Settings ▸ Other ▸ "Limit PAR2 processing to N of the M CPU cores": off by default (all
/// cores), persisted, clamped to this Mac's cores, and published to the box the PAR2 engines
/// read at the start of every run.
@MainActor
final class CPUCoreLimitSettingsTests {
    private var suiteNames: [String] = []

    private func makeDefaults() -> UserDefaults {
        let name = "modernpar-cpu-limit-tests-\(UUID().uuidString)"
        suiteNames.append(name)
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    deinit {
        for name in suiteNames {
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
        }
    }

    @Test func offByDefaultMeaningEveryCore() {
        let limit = EngineThreadLimit(threadCount: 7)
        let settings = Settings(defaults: makeDefaults(), threadLimit: limit, machineCoreCount: 8)
        #expect(!settings.limitsCPUCores)
        #expect(settings.par2ThreadCount == 0)
        // Settings overwrites whatever the box held with the stored preference at launch.
        #expect(limit.threadCount == 0)
        // The stepper starts somewhere sensible the first time it is switched on.
        #expect((1...8).contains(settings.cpuCoreLimit))
    }

    @Test func turningItOnPublishesTheCountAndOffRestoresAllCores() {
        let limit = EngineThreadLimit()
        let settings = Settings(defaults: makeDefaults(), threadLimit: limit, machineCoreCount: 8)
        settings.cpuCoreLimit = 3
        #expect(limit.threadCount == 0)  // still off
        settings.limitsCPUCores = true
        #expect(limit.threadCount == 3)
        settings.cpuCoreLimit = 2
        #expect(limit.threadCount == 2)
        settings.limitsCPUCores = false
        #expect(limit.threadCount == 0)
        #expect(settings.cpuCoreLimit == 2)  // remembered for next time it is switched on
    }

    @Test func persistsAcrossLaunches() {
        let defaults = makeDefaults()
        let first = Settings(defaults: defaults, machineCoreCount: 8)
        first.limitsCPUCores = true
        first.cpuCoreLimit = 5

        let limit = EngineThreadLimit()
        let second = Settings(defaults: defaults, threadLimit: limit, machineCoreCount: 8)
        #expect(second.limitsCPUCores)
        #expect(second.cpuCoreLimit == 5)
        #expect(limit.threadCount == 5)  // the engines see it before any window opens
    }

    @Test func aStoredCountAboveThisMacsCoresIsClamped() {
        let defaults = makeDefaults()
        defaults.set(true, forKey: Settings.Keys.limitCPUCores)
        defaults.set(16, forKey: Settings.Keys.cpuCoreLimit)  // set on a bigger Mac
        let limit = EngineThreadLimit()
        let settings = Settings(defaults: defaults, threadLimit: limit, machineCoreCount: 4)
        #expect(settings.cpuCoreLimit == 4)
        #expect(settings.par2ThreadCount == 4)
        #expect(limit.threadCount == 4)
        // Read-only clamp: the stored choice is not rewritten until the user changes it.
        #expect(defaults.integer(forKey: Settings.Keys.cpuCoreLimit) == 16)
    }

    @Test func outOfRangeAssignmentsAreClamped() {
        let defaults = makeDefaults()
        let settings = Settings(defaults: defaults, machineCoreCount: 4)
        settings.limitsCPUCores = true
        settings.cpuCoreLimit = 0
        #expect(settings.cpuCoreLimit == 1)
        settings.cpuCoreLimit = 99
        #expect(settings.cpuCoreLimit == 4)
        #expect(defaults.integer(forKey: Settings.Keys.cpuCoreLimit) == 4)
        // A hand-edited zero in the plist reads as one core, never as "all cores".
        defaults.set(0, forKey: Settings.Keys.cpuCoreLimit)
        #expect(Settings(defaults: defaults, machineCoreCount: 4).par2ThreadCount == 1)
    }
}
