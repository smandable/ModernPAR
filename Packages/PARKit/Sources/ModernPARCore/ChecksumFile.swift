import Foundation

/// The two checksum-file formats ModernPAR checks: SFV (CRC-32) and MD5 lists. They carry
/// no recovery data, so a check can only say which files are intact, damaged or missing.
public enum ChecksumFormat: Sendable, Hashable {
    case sfv
    case md5

    /// The format a file's extension names, or nil when it is not a checksum file.
    public init?(fileExtension ext: String) {
        switch ext.lowercased() {
        case "sfv": self = .sfv
        case "md5": self = .md5
        default: return nil
        }
    }

    public init?(url: URL) { self.init(fileExtension: url.pathExtension) }

    /// What the window and the log call the file.
    public var displayName: String {
        switch self {
        case .sfv: return "SFV file"
        case .md5: return "MD5 file"
        }
    }

    /// The other format, tried when a file has no valid line in the one its name says.
    var other: ChecksumFormat { self == .sfv ? .md5 : .sfv }
}

/// The checksum a list records for one file.
public enum ChecksumValue: Sendable, Hashable {
    case crc32(UInt32)
    case md5(MD5Digest)

    /// The value as checksum files write it: lower-case hex.
    public var hex: String {
        switch self {
        case .crc32(let value):
            let digits = String(value, radix: 16)
            return String(repeating: "0", count: 8 - digits.count) + digits
        case .md5(let digest):
            return digest.bytes.map { byte in
                let digits = String(byte, radix: 16)
                return digits.count == 1 ? "0" + digits : digits
            }.joined()
        }
    }
}

/// One file named in a checksum file.
public struct ChecksumEntry: Sendable, Hashable, Identifiable {
    /// Stable for the same line of the same file: the window keeps its selection when a
    /// check re-reads the list.
    public let id: UUID
    /// The name as the list shows it: the safe relative path when there is one, otherwise
    /// the name as written.
    public let name: String
    /// The file's path inside the checksum file's folder, `/`-separated, with `.` and empty
    /// components removed. Nil when the name was refused: absolute, a drive letter, `..`, or
    /// control characters. A refused entry is listed but never touches the disk.
    public let relativePath: String?
    public let expected: ChecksumValue
    /// 1-based line number in the checksum file.
    public let line: Int
}

/// A parsed checksum file. Names and checksums are untrusted input: parsing is bounded in
/// size, line length and entry count, and never touches the disk beyond reading the file.
public struct ChecksumList: Sendable, Hashable {
    public var format: ChecksumFormat
    public var entries: [ChecksumEntry]
    /// Lines that were neither blank, a comment, nor a valid entry (including over-long
    /// ones), and the first of them. Comments are lines whose first non-blank character is
    /// `;` (SFV) or `#` / `;` (MD5); blank lines hold only spaces and tabs. A check of a list
    /// with skipped lines is never all correct (`ChecksumTally.linesNotUnderstood`).
    public var skippedLines = 0
    public var firstSkippedLine: Int?
    /// Lines repeating an earlier entry's name and checksum, left out of the list.
    public var duplicateLines = 0
    /// Names listed more than once with different checksums. Every such line stays in the
    /// list, so the file can match at most one of them.
    public var conflictingNames: [String] = []
    /// Entries whose name was not valid UTF-8 and was read as Windows-1252 (Latin-1 for the
    /// few bytes that code page leaves undefined).
    public var legacyEncodedNames = 0
    /// The file was named as the other format and parsed as this one.
    public var formatFromContent = false

    /// Entries whose name was refused (see `ChecksumEntry.relativePath`).
    public var refusedNames: Int { entries.filter { $0.relativePath == nil }.count }

    /// What the output pane says about the list after loading it.
    public func logLines(fileName: String) -> [String] {
        var lines = [
            "Loaded \(format.displayName) \(fileName) listing \(Self.files(entries.count))."
        ]
        if formatFromContent {
            lines.append(
                "\(fileName) is laid out as an \(format.displayName), not as its extension says; read it as one."
            )
        }
        if skippedLines > 0, let first = firstSkippedLine {
            lines.append(
                "\(Self.lines(skippedLines)) \(skippedLines == 1 ? "is" : "are") not a checksum entry, a comment or blank (first: line \(first)); the check cannot be all correct while \(skippedLines == 1 ? "it is" : "they are") there."
            )
        }
        if duplicateLines > 0 {
            lines.append(
                "Ignored \(Self.lines(duplicateLines)) repeating an earlier entry.")
        }
        for name in conflictingNames.prefix(20) {
            lines.append(
                "“\(name)” is listed more than once with different checksums; it can match only one of them."
            )
        }
        if conflictingNames.count > 20 {
            lines.append(
                "… and \(conflictingNames.count - 20) more names listed with different checksums.")
        }
        if legacyEncodedNames > 0 {
            lines.append(
                "\(Self.files(legacyEncodedNames)) named in a legacy encoding were read as Windows-1252."
            )
        }
        let refused = refusedNames
        if refused > 0 {
            lines.append(
                "\(Self.files(refused)) will not be checked: the name leads outside the checksum file's folder."
            )
        }
        return lines
    }

    static func files(_ count: Int) -> String {
        count == 1 ? "1 file" : "\(count.formatted()) files"
    }

    static func lines(_ count: Int) -> String {
        count == 1 ? "1 line" : "\(count.formatted()) lines"
    }
}

public enum ChecksumFileError: Error, Equatable, Sendable {
    /// Larger than `ChecksumFileParser.maxFileBytes`.
    case tooLarge
    /// More entries than `ChecksumFileParser.maxEntries`.
    case tooManyEntries
    /// Not one valid entry in either format.
    case noEntries
    /// Not a plain file, or it could not be read.
    case unreadable(String)

    /// The explanation for the output pane.
    public func message(fileName: String) -> String {
        switch self {
        case .tooLarge:
            return
                "\(fileName) is larger than \(ChecksumFileParser.maxFileBytes / (1 << 20)) MB, too large to be a checksum file."
        case .tooManyEntries:
            return
                "\(fileName) lists more than \(ChecksumFileParser.maxEntries.formatted()) files, more than ModernPAR checks from one checksum file."
        case .noEntries:
            return
                "\(fileName) is not a checksum file: it has no line naming a file with a valid SFV (CRC-32) or MD5 checksum."
        case .unreadable(let reason):
            return "Could not read \(fileName): \(reason)."
        }
    }
}

/// Reads SFV and MD5 checksum files.
///
/// SFV: `name crc32` per line, the checksum being the last whitespace-separated field (so
/// names may contain spaces), `;` comments. MD5: the GNU form `hash  name` / `hash *name`
/// (with coreutils' `\` escaping) and the BSD form `MD5 (name) = hash`, `#` comments. Both:
/// blank lines, CR, LF or CRLF line ends, a UTF-8 BOM, UTF-16 with a BOM, either hex case,
/// `\` as a path separator. A name that is not valid UTF-8 is read as Windows-1252.
public enum ChecksumFileParser {
    /// Beyond this the file is refused unread: 100,000 entries with long names fit in a few
    /// megabytes.
    public static let maxFileBytes = 32 << 20
    /// Longer lines are skipped (a path of 1,024 four-byte characters is 4 KB).
    public static let maxLineBytes = 16 << 10
    /// More entries than this and the file is refused. Three times the PAR2 file limit, and
    /// still a list the window can hold.
    public static let maxEntries = 100_000

    /// Reads and parses the checksum file at `url`. Never blocks on a FIFO or device and
    /// never reads more than `maxFileBytes + 1` bytes.
    public static func load(_ url: URL) throws -> ChecksumList {
        let data = try ChecksumFileIO.readRegularFile(at: url.path, limit: maxFileBytes)
        let format = ChecksumFormat(url: url) ?? .sfv
        return try parse(data, format: format)
    }

    /// Parses `data` as `format`; when no line is valid in that format, as the other one.
    public static func parse(_ data: Data, format: ChecksumFormat) throws -> ChecksumList {
        guard data.count <= maxFileBytes else { throw ChecksumFileError.tooLarge }
        let bytes = normalizedBytes(data)
        var list = try parse(bytes: bytes, format: format)
        if list.entries.isEmpty {
            let other = try parse(bytes: bytes, format: format.other)
            if !other.entries.isEmpty {
                list = other
                list.formatFromContent = true
            }
        }
        guard !list.entries.isEmpty else { throw ChecksumFileError.noEntries }
        return list
    }

    /// UTF-8 bytes without a BOM. UTF-16 files (with a BOM, as Windows tools write them) are
    /// transcoded; a UTF-16 file that does not decode yields nothing.
    static func normalizedBytes(_ data: Data) -> [UInt8] {
        let raw = [UInt8](data)
        if raw.starts(with: [0xEF, 0xBB, 0xBF]) { return Array(raw.dropFirst(3)) }
        if raw.starts(with: [0xFF, 0xFE]) || raw.starts(with: [0xFE, 0xFF]) {
            guard let text = String(data: data, encoding: .utf16) else { return [] }
            var utf8 = Array(text.utf8)
            // Foundation keeps a decoded BOM as U+FEFF on some paths.
            if utf8.starts(with: [0xEF, 0xBB, 0xBF]) { utf8.removeFirst(3) }
            return utf8
        }
        return raw
    }

    private static func parse(bytes: [UInt8], format: ChecksumFormat) throws -> ChecksumList {
        var list = ChecksumList(format: format, entries: [])
        // Name key → the checksums seen for it, for duplicates and conflicts.
        var seen: [String: Set<ChecksumValue>] = [:]
        var conflicted: Set<String> = []
        var lineNumber = 0
        var start = 0
        let count = bytes.count
        while start < count {
            // A line ends at CR, LF or CRLF.
            var end = start
            while end < count, bytes[end] != 0x0A, bytes[end] != 0x0D { end += 1 }
            lineNumber += 1
            let next: Int
            if end < count, bytes[end] == 0x0D, end + 1 < count, bytes[end + 1] == 0x0A {
                next = end + 2
            } else {
                next = end + 1
            }
            defer { start = next }
            let length = end - start
            if length == 0 { continue }
            guard length <= maxLineBytes else {
                list.skip(lineNumber)
                continue
            }
            let line = bytes[start..<end]
            switch parseLine(line, format: format) {
            case .ignore:
                continue
            case .invalid:
                list.skip(lineNumber)
            case .entry(let nameBytes, let value):
                let decoded = decodeName(nameBytes)
                if decoded.legacy { list.legacyEncodedNames += 1 }
                let path = safeRelativePath(decoded.name)
                let shown = path ?? decoded.name
                let key = (path ?? "\u{0}" + decoded.name).precomposedStringWithCanonicalMapping
                if let values = seen[key] {
                    if values.contains(value) {
                        list.duplicateLines += 1
                        if decoded.legacy { list.legacyEncodedNames -= 1 }
                        continue
                    }
                    if conflicted.insert(key).inserted { list.conflictingNames.append(shown) }
                }
                seen[key, default: []].insert(value)
                guard list.entries.count < maxEntries else {
                    throw ChecksumFileError.tooManyEntries
                }
                list.entries.append(
                    ChecksumEntry(
                        id: entryID(line: lineNumber, name: shown, value: value),
                        name: shown, relativePath: path, expected: value, line: lineNumber))
            }
        }
        return list
    }

    private enum LineResult {
        case ignore
        case invalid
        case entry(name: ArraySlice<UInt8>, value: ChecksumValue)
    }

    private static func parseLine(_ line: ArraySlice<UInt8>, format: ChecksumFormat)
        -> LineResult
    {
        // Leading and trailing blanks are layout, not part of the line's meaning, except
        // inside a GNU md5 name (handled there).
        var lo = line.startIndex
        var hi = line.endIndex
        while lo < hi, isBlank(line[lo]) { lo += 1 }
        if lo == hi { return .ignore }
        switch format {
        case .sfv:
            if line[lo] == UInt8(ascii: ";") { return .ignore }
            while hi > lo, isBlank(line[hi - 1]) { hi -= 1 }
            return parseSFV(line[lo..<hi])
        case .md5:
            if line[lo] == UInt8(ascii: "#") || line[lo] == UInt8(ascii: ";") { return .ignore }
            if let bsd = parseBSD(line[lo..<hi]) { return bsd }
            return parseGNU(line[lo..<hi])
        }
    }

    /// `name<blanks>crc32` — the checksum is the last field, so a name may hold blanks.
    private static func parseSFV(_ line: ArraySlice<UInt8>) -> LineResult {
        var split = line.endIndex
        while split > line.startIndex, !isBlank(line[split - 1]) { split -= 1 }
        let hex = line[split...]
        guard hex.count == 8, let value = parseHex(hex) else { return .invalid }
        var nameEnd = split
        while nameEnd > line.startIndex, isBlank(line[nameEnd - 1]) { nameEnd -= 1 }
        guard nameEnd > line.startIndex, nameEnd < split else { return .invalid }
        let crc = value.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return .entry(name: line[line.startIndex..<nameEnd], value: .crc32(crc))
    }

    /// GNU coreutils: `hash<space><space|*>name`, a leading `\` meaning the name escapes
    /// `\\` and `\n`. A single blank before the name is accepted too (many tools write it).
    private static func parseGNU(_ line: ArraySlice<UInt8>) -> LineResult {
        var i = line.startIndex
        let escaped = line[i] == UInt8(ascii: "\\")
        if escaped { i += 1 }
        guard line.endIndex - i > 33, let digest = parseHex(line[i..<(i + 32)]) else {
            return .invalid
        }
        i += 32
        guard isBlank(line[i]) else { return .invalid }
        i += 1
        if i < line.endIndex, line[i] == UInt8(ascii: " ") || line[i] == UInt8(ascii: "*") {
            i += 1
        }
        // Trailing blanks belong to the line ending of a hand-edited file far more often
        // than to a real name.
        var end = line.endIndex
        while end > i, isBlank(line[end - 1]) { end -= 1 }
        guard end > i else { return .invalid }
        var name = line[i..<end]
        if escaped {
            guard let unescaped = unescapeGNU(name) else { return .invalid }
            name = unescaped[...]
        }
        return .entry(name: name, value: .md5(MD5Digest(bytes: Data(digest))!))
    }

    /// BSD `md5`: `MD5 (name) = hash`. Nil when the line does not start that way.
    private static func parseBSD(_ line: ArraySlice<UInt8>) -> LineResult? {
        let prefix = Array("MD5".utf8)
        guard line.count > prefix.count, Array(line.prefix(3)) == prefix else { return nil }
        var i = line.startIndex + 3
        while i < line.endIndex, isBlank(line[i]) { i += 1 }
        guard i < line.endIndex, line[i] == UInt8(ascii: "(") else { return nil }
        let nameStart = i + 1
        var end = line.endIndex
        while end > nameStart, isBlank(line[end - 1]) { end -= 1 }
        guard end - nameStart >= 32, let digest = parseHex(line[(end - 32)..<end]) else {
            return .invalid
        }
        var j = end - 32
        while j > nameStart, isBlank(line[j - 1]) { j -= 1 }
        guard j > nameStart, line[j - 1] == UInt8(ascii: "=") else { return .invalid }
        j -= 1
        while j > nameStart, isBlank(line[j - 1]) { j -= 1 }
        guard j > nameStart, line[j - 1] == UInt8(ascii: ")") else { return .invalid }
        let nameEnd = j - 1
        guard nameEnd > nameStart else { return .invalid }
        return .entry(name: line[nameStart..<nameEnd], value: .md5(MD5Digest(bytes: Data(digest))!))
    }

    private static func unescapeGNU(_ name: ArraySlice<UInt8>) -> [UInt8]? {
        var out: [UInt8] = []
        out.reserveCapacity(name.count)
        var i = name.startIndex
        while i < name.endIndex {
            let byte = name[i]
            if byte == UInt8(ascii: "\\") {
                guard i + 1 < name.endIndex else { return nil }
                switch name[i + 1] {
                case UInt8(ascii: "\\"): out.append(UInt8(ascii: "\\"))
                case UInt8(ascii: "n"): out.append(0x0A)
                default: return nil
                }
                i += 2
            } else {
                out.append(byte)
                i += 1
            }
        }
        return out
    }

    private static func isBlank(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 }

    /// Hex digits (either case) as bytes; nil for an odd count or any other character.
    private static func parseHex(_ digits: ArraySlice<UInt8>) -> [UInt8]? {
        guard digits.count % 2 == 0 else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(digits.count / 2)
        var i = digits.startIndex
        while i < digits.endIndex {
            guard let high = hexValue(digits[i]), let low = hexValue(digits[i + 1]) else {
                return nil
            }
            out.append(high << 4 | low)
            i += 2
        }
        return out
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x41...0x46: return byte - 0x41 + 10
        case 0x61...0x66: return byte - 0x61 + 10
        default: return nil
        }
    }

    // MARK: - Names

    /// UTF-8 when the bytes are valid UTF-8; otherwise Windows-1252, the code page most
    /// Windows tools wrote SFV files in, with the five bytes it leaves undefined read as
    /// Latin-1 so every byte decodes to something.
    static func decodeName(_ bytes: ArraySlice<UInt8>) -> (name: String, legacy: Bool) {
        if let utf8 = String(bytes: bytes, encoding: .utf8) { return (utf8, false) }
        var scalars = String.UnicodeScalarView()
        for byte in bytes {
            if byte >= 0x80, byte <= 0x9F, let mapped = cp1252High[Int(byte - 0x80)] {
                scalars.append(mapped)
            } else {
                scalars.append(Unicode.Scalar(byte))
            }
        }
        return (String(scalars), true)
    }

    /// Windows-1252's 0x80–0x9F; nil where the code page defines nothing.
    private static let cp1252High: [Unicode.Scalar?] = [
        "\u{20AC}", nil, "\u{201A}", "\u{0192}", "\u{201E}", "\u{2026}", "\u{2020}", "\u{2021}",
        "\u{02C6}", "\u{2030}", "\u{0160}", "\u{2039}", "\u{0152}", nil, "\u{017D}", nil,
        nil, "\u{2018}", "\u{2019}", "\u{201C}", "\u{201D}", "\u{2022}", "\u{2013}", "\u{2014}",
        "\u{02DC}", "\u{2122}", "\u{0161}", "\u{203A}", "\u{0153}", nil, "\u{017E}", "\u{0178}",
    ]

    /// The name as a path relative to the checksum file's folder, or nil when it may not be
    /// followed: empty, absolute (`/x`, `\\server\x`, `C:\x`), climbing (`..`), or holding a
    /// control character (a NUL would cut the path short at the system call). Backslashes
    /// are separators; `.` and empty components are dropped.
    public static func safeRelativePath(_ name: String) -> String? {
        guard !name.isEmpty else { return nil }
        for scalar in name.unicodeScalars where scalar.value < 0x20 || scalar.value == 0x7F {
            return nil
        }
        let slashed = name.replacingOccurrences(of: "\\", with: "/")
        if slashed.hasPrefix("/") { return nil }
        let utf8 = Array(slashed.utf8)
        if utf8.count >= 2, utf8[1] == UInt8(ascii: ":"),
            (0x41...0x5A).contains(utf8[0]) || (0x61...0x7A).contains(utf8[0])
        {
            return nil
        }
        var components: [Substring] = []
        for component in slashed.split(separator: "/", omittingEmptySubsequences: true) {
            if component == "." { continue }
            if component == ".." { return nil }
            components.append(component)
        }
        guard !components.isEmpty else { return nil }
        return components.joined(separator: "/")
    }

    /// Derived from the entry, so re-reading an unchanged file gives the same ids.
    static func entryID(line: Int, name: String, value: ChecksumValue) -> UUID {
        MD5Digest.hash(parts: [
            Data("\(line)".utf8), Data([0]), Data(name.utf8), Data([0]), Data(value.hex.utf8),
        ]).uuid
    }
}

extension ChecksumList {
    fileprivate mutating func skip(_ line: Int) {
        skippedLines += 1
        if firstSkippedLine == nil { firstSkippedLine = line }
    }
}
