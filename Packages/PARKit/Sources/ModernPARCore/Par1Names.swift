import Foundation

/// When two names in a PAR1 set are one file in the set's folder. That depends on the
/// volume: on a case-insensitive Mac disk "README" and "readme" are one file, on a
/// case-sensitive one they are two, and a set made there lists both. Two names collide only
/// when they would name one file in that folder on that volume:
///
/// - when either name is on disk, the file system answers: they collide exactly when both
///   lead to the same directory entry;
/// - when neither is, by the volume's rule: Unicode canonical composition always (APFS and
///   HFS+ ignore normalization), plus the case folding APFS does when the volume ignores
///   case.
struct Par1FolderNames {
    let folder: URL
    let caseSensitive: Bool

    init(folder: URL) {
        self.folder = folder
        let values = try? folder.resourceValues(forKeys: [
            .volumeSupportsCaseSensitiveNamesKey, .volumeIsLocalKey, .volumeTypeNameKey,
        ])
        self.caseSensitive = Self.trustsCaseSensitivity(
            flag: values?.volumeSupportsCaseSensitiveNames, isLocal: values?.volumeIsLocal,
            typeName: values?.volumeTypeName)
    }

    /// The volume's own "case-sensitive" answer is believed only for a local disk of a
    /// format that really can be (APFS, HFS+ as HFSX). A network volume can report it while
    /// the server's disk folds case (NFS or SMB in front of NTFS), and judging case-blind
    /// there only ever refuses a set, never lets two names land on one file.
    static func trustsCaseSensitivity(flag: Bool?, isLocal: Bool?, typeName: String?) -> Bool {
        guard flag == true, isLocal == true, let typeName else { return false }
        return ["apfs", "hfs"].contains(typeName.lowercased())
    }

    /// The form under which two names are one file on a case-insensitive APFS disk:
    /// canonical composition, then case folding as APFS does it. APFS also folds the old
    /// Cyrillic letter variants U+1C80–U+1C88 to their capitals, which Foundation's folding
    /// leaves alone, and it does not fold dotless ı into i (upper-casing first would).
    /// Checked against APFS for every cased letter pair in Unicode up to U+2FFFF.
    static func looseKey(_ name: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in name.precomposedStringWithCanonicalMapping.unicodeScalars {
            if (0x1C80...0x1C88).contains(scalar.value) {
                scalars.append(contentsOf: String(scalar).uppercased().unicodeScalars)
            } else {
                scalars.append(scalar)
            }
        }
        return String(scalars).folding(options: .caseInsensitive, locale: nil)
    }

    /// The key two names share when this volume treats them as one file, by its rule alone.
    func key(_ name: String) -> String {
        caseSensitive ? name.precomposedStringWithCanonicalMapping : Self.looseKey(name)
    }

    /// True when `a` and `b` name one file in the folder.
    func sameFile(_ a: String, _ b: String) -> Bool {
        if a.utf8.elementsEqual(b.utf8) { return true }
        guard Self.looseKey(a) == Self.looseKey(b) else { return false }
        let first = entry(a)
        let second = entry(b)
        if first != nil || second != nil { return first == second }
        return key(a) == key(b)
    }

    /// The first two names in `names` that are one file in the folder.
    func firstCollision(in names: [String]) -> (String, String)? {
        var groups: [String: [String]] = [:]
        for name in names {
            let loose = Self.looseKey(name)
            if let earlier = groups[loose]?.first(where: { sameFile($0, name) }) {
                return (earlier, name)
            }
            groups[loose, default: []].append(name)
        }
        return nil
    }

    /// The directory entry `name` leads to (the link itself for a symbolic link), nil when
    /// nothing has that name.
    private func entry(_ name: String) -> [UInt64]? {
        var info = stat()
        guard lstat(folder.appendingPathComponent(name).path, &info) == 0 else { return nil }
        return [UInt64(UInt32(bitPattern: info.st_dev)), info.st_ino]
    }
}

extension String {
    /// The name as a log line shows it. A file name may hold any character but `/` and NUL,
    /// including line breaks and the controls that reorder text, so control characters,
    /// line and paragraph separators and bidirectional controls are written as `\u{…}`: a
    /// name can neither split a log line nor imitate another one.
    var par1Shown: String {
        var shown = ""
        for scalar in unicodeScalars {
            let value = scalar.value
            let hidden =
                scalar.properties.generalCategory == .control
                || value == 0x2028 || value == 0x2029
                || (0x202A...0x202E).contains(value) || (0x2066...0x2069).contains(value)
                || value == 0x200E || value == 0x200F || value == 0x061C
            if hidden {
                shown += "\\u{\(String(value, radix: 16, uppercase: true))}"
            } else {
                shown.unicodeScalars.append(scalar)
            }
        }
        return shown
    }
}
