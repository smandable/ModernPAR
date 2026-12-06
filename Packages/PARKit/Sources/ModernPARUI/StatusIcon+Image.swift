import ModernPARCore
import SwiftUI

/// Renders a `StatusIcon` as an SF Symbol. Phase 8 may swap in the original's bespoke .icns art;
/// SF Symbols give us a crisp, native, accessible default now.
///
/// The symbol alone means nothing to VoiceOver (it read the OK check mark as "Selected"), so
/// the icon carries the status in words as its label, and as a tooltip for sighted users.
public struct StatusIconImage: View {
    let icon: StatusIcon
    let text: String

    /// `text` is the file's own status in words (`FileStatus.statusText`); without it the
    /// icon category's wording is used.
    public init(icon: StatusIcon, text: String? = nil) {
        self.icon = icon
        self.text = text ?? icon.statusText
    }

    public var body: some View {
        symbol
            .accessibilityLabel(text)
            .help(text)
    }

    @ViewBuilder
    private var symbol: some View {
        switch icon {
        case .neutral:
            Image(systemName: "circle.dotted").foregroundStyle(.secondary)
        case .ok:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .recoverable:
            // A black mark in a yellow triangle, like a caution sign: yellow alone was pale on
            // white rows. (Multicolor draws the same pale triangle in the light appearance.)
            Image(systemName: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.palette)
                .foregroundStyle(Color.black, Color.yellow)
        case .error:
            Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        case .notInVolumeSet:
            Image(systemName: "questionmark.circle").foregroundStyle(.secondary)
        }
    }
}
