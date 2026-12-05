import SwiftUI

/// Wording for VoiceOver where the screen relies on colour.
enum SpokenMessage {
    /// A create-window summary message: the colour that marks a problem on screen (red for
    /// an error, orange for files that could not be added) is spoken as a word.
    static func text(_ message: String, color: Color) -> String {
        if color == .red { return "Error: " + message }
        if color == .orange { return "Warning: " + message }
        return message
    }
}
