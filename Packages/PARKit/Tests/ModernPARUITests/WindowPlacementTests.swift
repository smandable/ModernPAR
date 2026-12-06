import CoreGraphics
import Testing

@testable import ModernPARUI

/// New windows open at the size the last one really had, title bar and toolbar included, and
/// step down and right instead of opening exactly on top of another window.
struct WindowPlacementTests {
    @Test func theWholeWindowIsRemembered() {
        let frame = CGRect(x: 100, y: 200, width: 700, height: 480)
        #expect(WindowPlacement.sizeToRemember(frame: frame, isFullScreen: false) == frame.size)
    }

    @Test func rememberingTheSizeAWindowOpenedAtNeverShrinksTheNext() {
        // Each window opens at the remembered size and reports its own frame back: the
        // size stays put window after window.
        var size = CGSize(width: 700, height: 480)
        for _ in 0..<4 {
            let opened = CGRect(origin: .zero, size: size)
            size = WindowPlacement.sizeToRemember(frame: opened, isFullScreen: false) ?? .zero
        }
        #expect(size == CGSize(width: 700, height: 480))
    }

    @Test func aFullScreenWindowIsNotASizeToOpenAt() {
        let frame = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        #expect(WindowPlacement.sizeToRemember(frame: frame, isFullScreen: true) == nil)
        #expect(WindowPlacement.sizeToRemember(frame: .zero, isFullScreen: false) == nil)
    }

    @Test func aWindowOnTopOfAnotherStepsDownAndRight() {
        let topLeft = CGPoint(x: 100, y: 800)
        #expect(
            WindowPlacement.cascadedTopLeft(topLeft, occupied: [topLeft])
                == CGPoint(x: 122, y: 778))
    }

    @Test func itStepsPastEveryWindowAlreadyCascaded() {
        let occupied = [CGPoint(x: 100, y: 800), CGPoint(x: 122, y: 778), CGPoint(x: 144, y: 756)]
        #expect(
            WindowPlacement.cascadedTopLeft(CGPoint(x: 100, y: 800), occupied: occupied)
                == CGPoint(x: 166, y: 734))
    }

    @Test func aWindowInAPlaceOfItsOwnStaysThere() {
        #expect(
            WindowPlacement.cascadedTopLeft(
                CGPoint(x: 300, y: 600), occupied: [CGPoint(x: 100, y: 800)]) == nil)
        #expect(WindowPlacement.cascadedTopLeft(CGPoint(x: 300, y: 600), occupied: []) == nil)
    }
}
