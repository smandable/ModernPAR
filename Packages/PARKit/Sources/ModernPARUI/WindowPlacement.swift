import AppKit
import SwiftUI

/// Where a new window goes and the size new windows open at. The scene's `defaultSize` is the
/// whole window, title bar and toolbar included, so the size to remember is the window's
/// frame: remembering the content's size made each new window 52 points shorter than the
/// last, down to the minimum. A new window placed exactly on top of another moves down and
/// to the right, as macOS cascades windows.
@MainActor
public enum WindowPlacement {
    /// AppKit's cascade step.
    nonisolated static let cascadeStep: CGFloat = 22

    /// Windows that appear while the app is still launching are the system's restored ones,
    /// at the frames it saved: those are left where they are.
    private static var launchFinished = false

    /// Called once launching has finished; windows after this are new ones.
    public static func markLaunchFinished() { launchFinished = true }

    /// The size to remember for new windows, or nil for a frame that is not one to open
    /// at: a full-screen window, or one with no size.
    nonisolated static func sizeToRemember(frame: CGRect, isFullScreen: Bool) -> CGSize? {
        guard !isFullScreen, frame.width > 0, frame.height > 0 else { return nil }
        return frame.size
    }

    /// Where a new window whose top-left corner is `topLeft` goes so that it sits exactly on
    /// no other window, or nil when it already does. Steps down and right from the first
    /// free position; gives up after a screenful of steps.
    nonisolated static func cascadedTopLeft(_ topLeft: CGPoint, occupied: [CGPoint]) -> CGPoint? {
        func taken(_ point: CGPoint) -> Bool {
            occupied.contains { abs($0.x - point.x) < 1 && abs($0.y - point.y) < 1 }
        }
        guard taken(topLeft) else { return nil }
        var point = topLeft
        for _ in 0..<30 {
            point = CGPoint(x: point.x + cascadeStep, y: point.y - cascadeStep)
            if !taken(point) { return point }
        }
        return nil
    }

    /// Moves `window` off any other visible window of the app it sits exactly on.
    static func cascade(_ window: NSWindow) {
        // A window in a tab group shares the group's frame: moving it would move them all.
        guard launchFinished, !window.styleMask.contains(.fullScreen), window.tabbedWindows == nil
        else { return }
        let others = NSApp.windows.filter {
            $0 !== window && $0.isVisible && !$0.isMiniaturized && $0.tabbedWindows == nil
                && $0.level == window.level
        }
        let topLeft = CGPoint(x: window.frame.minX, y: window.frame.maxY)
        guard
            let point = cascadedTopLeft(
                topLeft, occupied: others.map { CGPoint(x: $0.frame.minX, y: $0.frame.maxY) })
        else { return }
        window.setFrameTopLeftPoint(point)
        if let screen = window.screen ?? NSScreen.main {
            window.setFrame(window.constrainFrameRect(window.frame, to: screen), display: false)
        }
    }
}

/// An invisible view that places its window when it first appears (`WindowPlacement`) and,
/// with `remember`, reports the window's size each time it changes.
struct WindowFrameKeeper: NSViewRepresentable {
    let remember: ((CGSize) -> Void)?

    func makeNSView(context: Context) -> KeeperView {
        let view = KeeperView()
        view.remember = remember
        return view
    }

    func updateNSView(_ view: KeeperView, context: Context) {
        view.remember = remember
    }

    final class KeeperView: NSView {
        var remember: ((CGSize) -> Void)?
        private var observer: NSObjectProtocol?
        private weak var placed: NSWindow?

        /// Also called with no window as the view leaves its window, which removes the
        /// observer: nothing is left registered once the window has gone.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            guard let window else { return }
            if placed !== window {
                placed = window
                // After SwiftUI has given the window its first frame.
                DispatchQueue.main.async { [weak window] in
                    guard let window else { return }
                    MainActor.assumeIsolated {
                        WindowPlacement.cascade(window)
                        self.report(window)
                    }
                }
            }
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.didResizeNotification, object: window, queue: .main
            ) { [weak self] note in
                guard let window = note.object as? NSWindow else { return }
                MainActor.assumeIsolated { self?.report(window) }
            }
        }

        private func report(_ window: NSWindow) {
            guard let remember,
                let size = WindowPlacement.sizeToRemember(
                    frame: window.frame, isFullScreen: window.styleMask.contains(.fullScreen))
            else { return }
            remember(size)
        }
    }
}
