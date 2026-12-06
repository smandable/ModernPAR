import Foundation

/// Splits and tests path text one Unicode scalar at a time, the way the disk and the engines
/// read it.
///
/// Swift's own `String` operations work on whole characters, and a `/` followed by a combining
/// mark (`/` + U+0301) is one character that is not `/`: `"../\u{301}x".split(separator: "/")`
/// gives a single part, and `hasPrefix("/")` is false for `"/\u{301}x"`. The disk still reads
/// both as `/`. Every name that comes from an archive, a recovery file or a checksum file is
/// therefore split and tested here, never with the character-based operations.
public enum PathText {
    /// The parts of `path` between `/` scalars. With `omittingEmpty`, empty parts (from a
    /// leading, trailing or doubled `/`) are left out.
    public static func parts(_ path: some StringProtocol, omittingEmpty: Bool = true) -> [String] {
        var parts: [String] = []
        var current = String.UnicodeScalarView()
        for scalar in path.unicodeScalars {
            if scalar == "/" {
                if !omittingEmpty || !current.isEmpty { parts.append(String(current)) }
                current = String.UnicodeScalarView()
            } else {
                current.append(scalar)
            }
        }
        if !omittingEmpty || !current.isEmpty { parts.append(String(current)) }
        return parts
    }

    /// What follows the last `/` scalar: the whole text when there is none, and an empty
    /// string when the text ends with `/`.
    public static func lastPart(_ path: some StringProtocol) -> String {
        let scalars = path.unicodeScalars
        guard let slash = scalars.lastIndex(of: "/") else { return String(path) }
        return String(String.UnicodeScalarView(scalars[scalars.index(after: slash)...]))
    }

    /// `path` with every `\` scalar written as `/`.
    public static func slashed(_ path: some StringProtocol) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in path.unicodeScalars {
            scalars.append(scalar == "\\" ? "/" : scalar)
        }
        return String(scalars)
    }

    /// Whether `path` holds a `/` scalar anywhere.
    public static func containsSlash(_ path: some StringProtocol) -> Bool {
        path.unicodeScalars.contains("/")
    }

    /// Whether `text` starts with exactly the scalars of `prefix`.
    public static func hasPrefix(_ text: some StringProtocol, _ prefix: some StringProtocol)
        -> Bool
    {
        text.unicodeScalars.starts(with: prefix.unicodeScalars)
    }

    /// Whether `text` ends with exactly the scalars of `suffix`.
    public static func hasSuffix(_ text: some StringProtocol, _ suffix: some StringProtocol)
        -> Bool
    {
        text.unicodeScalars.reversed().starts(with: suffix.unicodeScalars.reversed())
    }

    /// `text` without the scalars of `prefix` in front, or nil when it does not start with
    /// them.
    public static func removingPrefix(_ prefix: some StringProtocol, from text: some StringProtocol)
        -> String?
    {
        guard hasPrefix(text, prefix) else { return nil }
        let count = prefix.unicodeScalars.count
        return String(String.UnicodeScalarView(text.unicodeScalars.dropFirst(count)))
    }
}
