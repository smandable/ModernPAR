import Foundation

/// Scratch preference domains for tests, so no test reads or writes the real preferences and
/// none leaves a file in ~/Library/Preferences. A domain named by a path keeps its file at that
/// path, so each domain lives in a temporary folder of its own instead (emptying a domain in
/// ~/Library/Preferences still leaves its file, and the preferences daemon writes it after any
/// delete). Call `removeAll` when the test is done (a `defer`, or the test class's `deinit`);
/// `deinit` does it as well.
final class ScratchDefaults: @unchecked Sendable {
    private let prefix: String
    private let lock = NSLock()
    private var folders: [URL] = []

    init(_ prefix: String) {
        self.prefix = prefix
    }

    deinit { removeAll() }

    /// A new, empty domain.
    func make() -> UserDefaults {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        lock.lock()
        folders.append(folder)
        lock.unlock()
        let name = Self.domain(in: folder)
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    /// Removes every domain made here, folder and all.
    func removeAll() {
        lock.lock()
        let made = folders
        folders = []
        lock.unlock()
        for folder in made {
            let name = Self.domain(in: folder)
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
            CFPreferencesAppSynchronize(name as CFString)
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private static func domain(in folder: URL) -> String {
        folder.appendingPathComponent("defaults").path
    }
}
