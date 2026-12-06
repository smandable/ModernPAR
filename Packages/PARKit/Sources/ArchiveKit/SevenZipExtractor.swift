import Foundation
import ModernPARCore

/// 7z extraction through the SYSTEM libarchive, on the same engine (and so the same staging,
/// placement, conflict, cancel and hostile-name rules) as `ZipExtractor`. Reads single `.7z`
/// files and `name.7z.001` splits. Encrypted 7z archives are refused up front: libarchive
/// cannot decrypt them. (v1.3)
public final class SevenZipExtractor: ArchiveExtractor, Sendable {
    private let trash: ExtractTrash

    /// `trash` moves an output that Overwrite replaces to the Trash (tests pass their own).
    public init(trash: ExtractTrash = .system) {
        self.trash = trash
    }

    private static let queue = DispatchQueue(
        label: "org.modernpar.7z-engine", qos: .userInitiated)

    public func extract(
        _ archive: SessionRoute,
        options: ExtractOptions,
        password: any PasswordProvider,
        conflicts: any ConflictResolver
    ) -> AsyncStream<EngineEvent> {
        LibArchiveEngine.extract(
            format: .sevenZip, on: Self.queue, archive, options: options, password: password,
            conflicts: conflicts, trash: trash)
    }
}

/// Pure logic for 7z volume sets (`name.7z.001`, `.002`, …, as 7-Zip's "split to volumes"
/// writes them) and the signature-header sanity check made before libarchive opens anything.
enum SevenZipVolumes {
    /// "7z\xBC\xAF\x27\x1C"
    static let signature: [UInt8] = [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]
    /// The fixed signature header every 7z archive starts with.
    static let signatureHeaderSize = 32

    struct Resolved: Equatable {
        var volumes: [URL]
        /// Lines for the log (e.g. "Opening the set from its first volume").
        var notes: [String]
    }

    /// The archive's files in order, or why extraction cannot start: the first volume is
    /// missing, a later one is missing, the archive is cut short, or it is not 7z at all.
    static func resolve(anchor: URL) -> Result<Resolved, EngineError> {
        var notes: [String] = []
        let first = RARVolumes.firstVolume(for: anchor)
        if first != anchor {
            notes.append("Opening the set from its first volume: \(first.lastPathComponent)")
        }
        if let missing = RARVolumes.missingFirstVolumeName(for: first) {
            return .failure(.volumeMissing(missing))
        }
        let isSplit = RARVolumes.numericSplitNumber(first.lastPathComponent) != nil
        let volumes = isSplit ? consecutiveVolumes(from: first) : [first]

        switch inspect(volumes) {
        case .notSevenZip:
            return .failure(
                .engine(code: 13, message: LibArchiveFormat.sevenZip.notValidMessage))
        case .complete, .undetermined:
            return .success(Resolved(volumes: volumes, notes: notes))
        case .short(let expected, let actual):
            let have = ByteCountFormatter.string(
                fromByteCount: Int64(clamping: actual), countStyle: .file)
            let need = ByteCountFormatter.string(
                fromByteCount: Int64(clamping: expected), countStyle: .file)
            guard isSplit, let last = volumes.last else {
                return .failure(
                    .engine(
                        code: 12,
                        message:
                            "The archive is incomplete: it is \(have) but needs \(need). It was probably cut short while downloading or copying."
                    ))
            }
            // Every volume but the last of a 7-Zip split has the same size: a full-size last
            // piece means the next one is simply not there; a short one may itself be cut.
            if volumes.count == 1 || fileSize(last) == fileSize(volumes[0]) {
                return .failure(.volumeMissing(nextVolumeName(after: last)))
            }
            return .failure(
                .engine(
                    code: 12,
                    message:
                        "The archive is incomplete: its volumes hold \(have) of the \(need) it needs. \(last.lastPathComponent) may be cut short, or later volumes may be missing."
                ))
        }
    }

    /// `first` and the siblings numbered directly after it (`.001`, `.002`, … up to the first
    /// gap), compared case-insensitively. A gap is not judged here: the signature header says
    /// how long the archive is, and `inspect` tells a missing volume from a spare file.
    static func consecutiveVolumes(from first: URL) -> [URL] {
        guard let start = RARVolumes.numericSplitNumber(first.lastPathComponent) else {
            return [first]
        }
        let folder = first.deletingLastPathComponent()
        let stem = (first.lastPathComponent as NSString).deletingPathExtension.lowercased()
        let siblings =
            (try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: nil, options: [])) ?? []
        var byNumber: [Int: URL] = [:]
        for sibling in siblings {
            let name = sibling.lastPathComponent
            guard let number = RARVolumes.numericSplitNumber(name),
                (name as NSString).deletingPathExtension.lowercased() == stem,
                byNumber[number] == nil
            else { continue }
            byNumber[number] = sibling
        }
        byNumber[start] = first
        var volumes: [URL] = []
        var number = start
        while let url = byNumber[number] {
            volumes.append(url)
            number += 1
        }
        return volumes
    }

    /// `name.7z.003` → `name.7z.004`, keeping the three-digit form.
    static func nextVolumeName(after url: URL) -> String {
        let name = url.lastPathComponent
        let stem = (name as NSString).deletingPathExtension
        let number = (RARVolumes.numericSplitNumber(name) ?? 0) + 1
        return stem + "." + String(format: "%03d", number)
    }

    /// The set's display / output-folder name: `name.7z.001` → `name`, `name.7z` → `name`,
    /// `name.001` → `name`.
    static func baseName(for url: URL) -> String {
        var name = url.lastPathComponent
        if RARVolumes.numericSplitNumber(name) != nil {
            name = (name as NSString).deletingPathExtension
        }
        if (name as NSString).pathExtension.lowercased() == "7z" {
            name = (name as NSString).deletingPathExtension
        }
        return name.isEmpty ? url.lastPathComponent : name
    }

    enum Inspection: Equatable {
        /// The files hold at least as many bytes as the signature header says the archive has.
        case complete
        /// The header's own checksum fails (or its numbers overflow): libarchive judges it.
        case undetermined
        /// The first file does not start with the 7z signature.
        case notSevenZip
        /// The archive needs `expected` bytes but the files hold only `actual`.
        case short(expected: UInt64, actual: UInt64)
    }

    /// Reads the signature header (magic, version, start-header CRC, next-header offset and
    /// size, next-header CRC) and compares the archive length it implies with the bytes on
    /// disk — a truncated download or a missing last volume otherwise reaches libarchive,
    /// which fails it with no error text at all.
    static func inspect(_ volumes: [URL]) -> Inspection {
        guard let first = volumes.first,
            let handle = try? FileHandle(forReadingFrom: first)
        else { return .notSevenZip }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: signatureHeaderSize),
            data.count >= signature.count
        else { return .notSevenZip }
        let bytes = [UInt8](data)
        guard Array(bytes.prefix(signature.count)) == signature else { return .notSevenZip }
        guard bytes.count == signatureHeaderSize else {
            return .short(
                expected: UInt64(signatureHeaderSize), actual: UInt64(bytes.count))
        }
        let startHeader = Array(bytes[12..<32])
        guard crc32(startHeader) == littleEndian(bytes, at: 8, count: 4) else {
            return .undetermined
        }
        let offset = littleEndian(bytes, at: 12, count: 8)
        let size = littleEndian(bytes, at: 20, count: 8)
        let (partial, overflowA) = offset.addingReportingOverflow(size)
        let (expected, overflowB) = partial.addingReportingOverflow(UInt64(signatureHeaderSize))
        guard !overflowA, !overflowB else { return .undetermined }
        let actual = volumes.reduce(UInt64(0)) { total, url in
            let (sum, overflow) = total.addingReportingOverflow(fileSize(url))
            return overflow ? .max : sum
        }
        return actual >= expected ? .complete : .short(expected: expected, actual: actual)
    }

    private static func littleEndian(_ bytes: [UInt8], at index: Int, count: Int) -> UInt64 {
        var value: UInt64 = 0
        for offset in (0..<count).reversed() {
            value = value << 8 | UInt64(bytes[index + offset])
        }
        return value
    }

    /// POSIX stat size (0 when unreadable).
    static func fileSize(_ url: URL) -> UInt64 {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return 0 }
        return UInt64(max(0, info.st_size))
    }

    /// CRC-32 (IEEE 802.3, reflected), as the 7z signature header uses.
    static func crc32(_ bytes: [UInt8]) -> UInt64 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc >> 1) ^ (0xEDB8_8320 & (0 &- (crc & 1)))
            }
        }
        return UInt64(~crc)
    }
}
