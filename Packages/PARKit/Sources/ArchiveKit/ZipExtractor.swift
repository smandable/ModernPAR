import Foundation
import ModernPARCore

/// Zip extraction through the SYSTEM libarchive (store/deflate/LZMA/ZSTD, Zip64, ZipCrypto and
/// WinZip AES decryption). The engine itself is `LibArchiveEngine`, shared with
/// `SevenZipExtractor`. (ARCHITECTURE.md §1.4; ROADMAP Phase 5)
public final class ZipExtractor: ArchiveExtractor, Sendable {
    public init() {}

    private static let queue = DispatchQueue(
        label: "org.modernpar.unzip-engine", qos: .userInitiated)

    public func extract(
        _ archive: SessionRoute,
        options: ExtractOptions,
        password: any PasswordProvider,
        conflicts: any ConflictResolver
    ) -> AsyncStream<EngineEvent> {
        LibArchiveEngine.extract(
            format: .zip, on: Self.queue, archive, options: options, password: password,
            conflicts: conflicts)
    }

    /// The shared hostile-name policy (see `LibArchiveEngine.safeRelativePath`).
    static func safeRelativePath(_ raw: String) -> String? {
        LibArchiveEngine.safeRelativePath(raw)
    }
}
