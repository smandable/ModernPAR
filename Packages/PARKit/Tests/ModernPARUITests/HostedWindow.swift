import AppKit
import SwiftUI

@testable import ModernPARCore
@testable import ModernPARUI

/// A `SetWindow` on screen in an off-screen-sized test window, so its appear and disappear
/// handlers, its Finder-open claimant and its reactions to the session run as in the app.
@MainActor
final class HostedWindow {
    let window: NSWindow
    /// Registrations with the shared Finder-open router before this window appeared.
    private let registrationsBefore: Int

    init(_ view: SetWindow, model: AppModel) {
        _ = NSApplication.shared
        // Bringing a window forward must not take focus from the developer's other apps.
        AppActivation.activate = {}
        registrationsBefore = OpenFilesBroker.shared.registrations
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

    /// Waits until this window, not one an earlier test left, receives Finder opens.
    func waitUntilClaiming() async {
        await Self.settle(until: {
            (OpenFilesBroker.shared.currentRegistration ?? 0) > registrationsBefore
        })
    }

    /// Lets the main run loop turn until `condition` holds, or `turns` × 20 ms pass. The
    /// default is long (30 s) so a loaded machine does not fail a wait that would succeed;
    /// a wait that holds returns at once.
    static func settle(turns: Int = 1500, until condition: () -> Bool = { false }) async {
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

/// The UI tests' scratch preference domains. A model outlives the call that makes it, so its
/// domain goes when the test process ends rather than when the test does.
let uiTestDefaults: ScratchDefaults = {
    let scratch = ScratchDefaults("modernpar-ui-tests")
    atexit { uiTestDefaults.removeAll() }
    return scratch
}()

/// A create that runs until its Cancel is pressed, then reports the set it had already
/// written, as the engine does for a Cancel that arrives after the last file is closed.
struct FinishesOnCancelCreator: Par2Creator {
    func create(_ request: CreateRequest) -> AsyncStream<EngineEvent> {
        AsyncStream { continuation in
            continuation.yield(.docStatusChanged(.creating))
            request.cancel?.onCancel {
                continuation.yield(.extractionPlaced(request.parFile))
                continuation.yield(.docStatusChanged(.createdSuccessfully))
                continuation.yield(.finished(.success(OperationSummary())))
                continuation.finish()
            }
        }
    }
}

/// A model with private settings, so no test touches the user's preferences.
@MainActor
func testModel(simultaneous: Bool = false) -> AppModel {
    let defaults = uiTestDefaults.make()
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
