import Foundation

/// Counts in words with a real plural ("1 file", "2,002 files") rather than "file(s)", for
/// log lines and labels.
public enum Plural {
    /// The count, grouped as the rest of the app shows numbers, and the noun to match.
    /// `plural` defaults to the noun with an "s".
    public static func count<N: BinaryInteger>(
        _ count: N, _ singular: String, _ plural: String? = nil
    ) -> String {
        "\(count.formatted()) \(word(count, singular, plural))"
    }

    /// The noun or verb that agrees with `count`: `word(n, "is", "are")`.
    public static func word<N: BinaryInteger>(
        _ count: N, _ singular: String, _ plural: String? = nil
    ) -> String {
        count == 1 ? singular : (plural ?? singular + "s")
    }
}
