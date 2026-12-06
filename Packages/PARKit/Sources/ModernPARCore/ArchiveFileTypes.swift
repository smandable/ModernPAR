import Foundation

/// File-type routing knowledge for archives — lets Core/UI route an opened URL to the
/// extraction flow without naming any extractor module. (ROADMAP Phase 4–5; `.001` splits
/// and SFX `.exe` forms in Phase 8; 7z in v1.3.)
public enum ArchiveFileTypes {
    /// "Rar!\x1A\x07" — shared prefix of the RAR4 and RAR5 signatures.
    static let rarMagic: [UInt8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07]

    /// `.rar`, an old-style continuation volume (`.r00` … `.z99`), a numeric split whose
    /// bytes actually start with the RAR signature (`.001`), or an SFX `.exe` carrying the
    /// signature in its head. Extension checks stay cheap; only the ambiguous forms read.
    public static func isRARArchive(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext == "rar" { return true }
        if ext.count == 3, let first = ext.first, first >= "r", first <= "z",
            ext.dropFirst().allSatisfy(\.isNumber)
        {
            return true
        }
        // name.001 splits: only when the piece IS the start of a RAR archive — any file
        // splitter can produce .001 of anything.
        if ext.count == 3, ext.allSatisfy(\.isNumber) {
            return sniffsAsRAR(url, scanLimit: rarMagic.count)
        }
        // SFX: an executable stub precedes the archive; the signature sits past the stub.
        if ext == "exe" {
            return sniffsAsRAR(url, scanLimit: 1 << 20)
        }
        return false
    }

    public static func isZipArchive(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "zip"
    }

    /// "7z\xBC\xAF\x27\x1C" — the 7z signature.
    static let sevenZipMagic: [UInt8] = [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]

    /// `.7z`, any volume of a `name.7z.001` split (the extractor starts from the first one
    /// itself), or a bare numeric split (`name.001`) whose bytes start with the 7z signature.
    public static func is7zArchive(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext == "7z" { return true }
        guard ext.count == 3, ext.allSatisfy(\.isNumber) else { return false }
        let stem = url.deletingPathExtension()
        if stem.pathExtension.lowercased() == "7z" { return true }
        return sniffs(url, startsWith: sevenZipMagic)
    }

    /// Anything one of the built-in extractors handles.
    public static func isArchive(_ url: URL) -> Bool {
        isRARArchive(url) || isZipArchive(url) || is7zArchive(url)
    }

    /// Whether the RAR signature appears within the file's first `scanLimit` bytes.
    static func sniffsAsRAR(_ url: URL, scanLimit: Int) -> Bool {
        guard let head = leadingBytes(of: url, count: scanLimit), head.count >= rarMagic.count
        else { return false }
        if scanLimit == rarMagic.count { return head == rarMagic }
        return Data(head).firstRange(of: Data(rarMagic)) != nil
    }

    /// Whether the file's first bytes are `magic`.
    static func sniffs(_ url: URL, startsWith magic: [UInt8]) -> Bool {
        leadingBytes(of: url, count: magic.count) == magic
    }

    /// Up to `count` leading bytes of a regular file (a link to one is followed); nil for
    /// anything else. A folder scan sniffs every `name.001` it meets, and a FIFO, socket or
    /// device with that name must never be opened: a FIFO's open waits for a writer, and its
    /// reads wait for data. So: stat first, open non-blocking, and confirm with fstat on the
    /// open descriptor, since the path could be swapped between the two.
    static func leadingBytes(of url: URL, count: Int) -> [UInt8]? {
        var info = stat()
        guard stat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        var bytes = [UInt8](repeating: 0, count: max(0, count))
        var filled = 0
        while filled < bytes.count {
            let got = bytes.withUnsafeMutableBytes { buffer in
                read(fd, buffer.baseAddress! + filled, buffer.count - filled)
            }
            if got < 0 && errno == EINTR { continue }
            guard got > 0 else { break }
            filled += got
        }
        return Array(bytes.prefix(filled))
    }
}
