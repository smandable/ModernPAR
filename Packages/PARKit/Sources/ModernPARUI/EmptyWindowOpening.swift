import ModernPARCore
import SwiftUI

/// Lets File ▸ Open…, Open Recent, Extract Archive…, New PAR2 Set and New PAR1 Set use the
/// key window when it is still empty and untouched, as a Finder open to a lone empty window
/// already does, instead of leaving that window behind. Offered only by such a window.
public struct EmptyWindowOpener {
    private let openHere: (URL, Data?) -> Void
    private let replaceWith: (SessionRoute) -> Void

    init(open: @escaping (URL, Data?) -> Void, replace: @escaping (SessionRoute) -> Void) {
        openHere = open
        replaceWith = replace
    }

    /// Opens `url` in the empty window (a PAR set, checksum file, archive or folder), or in a
    /// window of its own should the window have been taken meanwhile. `bookmark`, when given,
    /// is the item's saved bookmark (Open Recent), whose access the window keeps.
    public func open(_ url: URL, bookmark: Data? = nil) { openHere(url, bookmark) }

    /// Opens `route` in a new window and closes the empty one: a create window cannot be
    /// made out of a set window.
    public func replace(with route: SessionRoute) { replaceWith(route) }
}

extension FocusedValues {
    @Entry public var emptyWindowOpener: EmptyWindowOpener?
}

/// What the empty window's Open… button runs: File ▸ Open… into this window.
struct OpenFromEmptyWindowAction {
    let run: () -> Void
    func callAsFunction() { run() }
}

extension EnvironmentValues {
    @Entry var openFromEmptyWindow: OpenFromEmptyWindowAction?
}

/// The file list of a window that has nothing open: what it accepts, and an Open… button
/// that does what File ▸ Open… does.
struct EmptyWindowPlaceholder: View {
    static let title = "Nothing Open"
    static let message =
        "Open or drop a PAR2 or PAR1 file, an SFV or MD5 file, an archive, or a folder."

    @Environment(\.openFromEmptyWindow) private var openAction

    var body: some View {
        ContentUnavailableView {
            Label(Self.title, systemImage: "doc.badge.gearshape")
        } description: {
            Text(Self.message)
        } actions: {
            if let openAction {
                Button(MenuTitles.open) { openAction() }
            }
        }
    }
}
