import AppKit
import SwiftUI

@testable import ModernPARCore
@testable import ModernPARUI

/// A `SetWindow` on screen in an off-screen-sized test window, so its appear and disappear
/// handlers, its Finder-open claimant and its reactions to the session run as in the app.
@MainActor
final class HostedWindow {
    let window: NSWindow

    init(_ view: SetWindow, model: AppModel) {
        _ = NSApplication.shared
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view.environment(model))
        window.orderFront(nil)
    }

    /// Closes the window: its view leaves the screen, as when the user closes it.
    func close() {
        window.close()
        window.contentView = nil
    }

    /// Lets the main run loop turn until `condition` holds, or `turns` × 20 ms pass.
    static func settle(turns: Int = 100, until condition: () -> Bool = { false }) async {
        for _ in 0..<turns {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// An engine of every kind that stays silent until its run is cancelled.
struct SilentEngine: PAR2Engine, Par2Creator {
    func run(_ route: SessionRoute) -> AsyncStream<EngineEvent> { AsyncStream { _ in } }
    func create(_ request: CreateRequest) -> AsyncStream<EngineEvent> { AsyncStream { _ in } }
}

/// A model with private settings, so no test touches the user's preferences.
@MainActor
func testModel(simultaneous: Bool = false) -> AppModel {
    let defaults = UserDefaults(suiteName: "modernpar-ui-tests-\(UUID().uuidString)")!
    let settings = Settings(defaults: defaults)
    settings.simultaneousProcessing = simultaneous
    return AppModel(par2Engine: SilentEngine(), settings: settings)
}

/// A readable copy of the core tests' PAR2 fixture set, removed by `remove`.
struct ScratchSet {
    let folder: URL
    var index: URL { folder.appendingPathComponent("set.par2") }
    var volume: URL { folder.appendingPathComponent("set.vol0+1.par2") }

    init() throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("ModernPARCoreTests/Fixtures/par2cmdline")
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ui-set-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.copyItem(at: fixture, to: folder)
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }
}
