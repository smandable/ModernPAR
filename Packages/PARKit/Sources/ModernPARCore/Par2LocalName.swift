import Foundation

/// The par2→local filename translation: where a PAR2 member's Description-packet name lives
/// on disk.
public enum Par2LocalName {
    /// Mirrors `DescriptionPacket::TranslateFilenameFromPar2ToLocal` for macOS at nlNormal:
    /// '\' → '/', bytes < 32 → "%XX" (uppercase hex), then the engine's two path guards — a
    /// LEADING '/' becomes "%2F" and every "../" becomes "%2E%2E/" (descriptionpacket.cpp, the
    /// non-_WIN32 tail). The engine opens exactly this name, so anything that must find the
    /// file the engine verified (the roster, the file list's Show in Finder and Quick Look)
    /// goes through here.
    public static func translate(_ asciiName: String) -> String {
        let hexDigits = Array("0123456789ABCDEF".utf8)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(asciiName.utf8.count)
        for byte in asciiName.utf8 {
            if byte < 32 {
                bytes.append(UInt8(ascii: "%"))
                bytes.append(hexDigits[Int(byte >> 4)])
                bytes.append(hexDigits[Int(byte & 0x0F)])
            } else if byte == UInt8(ascii: "\\") {
                bytes.append(UInt8(ascii: "/"))
            } else {
                bytes.append(byte)
            }
        }
        if bytes.first == UInt8(ascii: "/") {
            bytes.replaceSubrange(0..<1, with: Array("%2F".utf8))
        }
        // The engine rewrites the ".." of every "../", left to right, leaving the slash.
        let dot = UInt8(ascii: ".")
        let slash = UInt8(ascii: "/")
        var guarded: [UInt8] = []
        guarded.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            if bytes[index] == dot, index + 2 < bytes.count, bytes[index + 1] == dot,
                bytes[index + 2] == slash
            {
                guarded.append(contentsOf: Array("%2E%2E".utf8))
                index += 2
            } else {
                guarded.append(bytes[index])
                index += 1
            }
        }
        return String(decoding: guarded, as: UTF8.self)
    }
}
