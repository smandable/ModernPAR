import Foundation
import ModernPARCore

/// Rewrites real PAR2 sets packet by packet, for engine tests that need input no conforming
/// creator writes. Every packet's MD5 and the set ID (the MD5 of the Main packet's body) are
/// recomputed, so the engine loads the result as a consistent set.
enum Par2Surgery {
    struct Packet {
        var type: Data
        var body: Data

        var typeName: String {
            String(decoding: type.prefix { $0 != 0 }.dropFirst(8), as: UTF8.self)
        }
    }

    static let mainType = Data("PAR 2.0\0Main\0\0\0\0".utf8)
    static let fileDescType = Data("PAR 2.0\0FileDesc".utf8)
    static let ifscType = Data("PAR 2.0\0IFSC\0\0\0\0".utf8)

    static func read(_ url: URL) throws -> [Packet] {
        let data = try Data(contentsOf: url)
        var packets: [Packet] = []
        var offset = data.startIndex
        while offset + 64 <= data.endIndex {
            guard data[offset..<offset + 8].elementsEqual(Data("PAR2\0PKT".utf8)) else {
                offset += 4
                continue
            }
            let length = data[offset + 8..<offset + 16].enumerated()
                .reduce(0) { $0 | (Int($1.element) << (8 * $1.offset)) }
            packets.append(
                Packet(
                    type: Data(data[offset + 48..<offset + 64]),
                    body: Data(data[offset + 64..<offset + length])))
            offset += length
        }
        return packets
    }

    static func encode(_ packets: [Packet], setID: Data) -> Data {
        var out = Data()
        for packet in packets {
            var body = packet.body
            while body.count % 4 != 0 { body.append(0) }
            var hashed = setID
            hashed.append(packet.type)
            hashed.append(body)
            out.append(Data("PAR2\0PKT".utf8))
            out.append(le64(UInt64(64 + body.count)))
            out.append(MD5Digest.hash(hashed).bytes)
            out.append(hashed)
        }
        return out
    }

    /// Applies `transform` to every packet of every `.par2` file in `folder` (return [] to drop
    /// a packet, several to add some) and writes the files back under the new set ID.
    static func rewrite(folder: URL, _ transform: (Packet) -> [Packet]) throws {
        let parFiles = try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "par2" }
        var rewritten: [URL: [Packet]] = [:]
        var mainBody: Data?
        for url in parFiles {
            let packets = try read(url).flatMap(transform)
            if let main = packets.first(where: { $0.type == mainType }) { mainBody = main.body }
            rewritten[url] = packets
        }
        guard let mainBody else { throw CocoaError(.fileReadCorruptFile) }
        let setID = MD5Digest.hash(mainBody).bytes
        for (url, packets) in rewritten {
            try encode(packets, setID: setID).write(to: url)
        }
    }

    // MARK: - Field helpers

    static func le64(_ value: UInt64) -> Data {
        Data((0..<8).map { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) })
    }
    static func le32(_ value: UInt32) -> Data {
        Data((0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * UInt32($0))) })
    }

    /// The Main packet body's parts: slice size, recoverable File IDs, non-recovery File IDs.
    static func mainParts(_ body: Data) -> (sliceSize: Data, recoverable: [Data], other: [Data]) {
        let bytes = [UInt8](body)
        let count = Int(bytes[8]) | Int(bytes[9]) << 8 | Int(bytes[10]) << 16 | Int(bytes[11]) << 24
        let ids = stride(from: 12, to: bytes.count, by: 16).map { Data(bytes[$0..<$0 + 16]) }
        return (Data(bytes[0..<8]), Array(ids.prefix(count)), Array(ids.dropFirst(count)))
    }

    static func mainBody(sliceSize: Data, recoverable: [Data], other: [Data]) -> Data {
        var body = sliceSize
        body.append(le32(UInt32(recoverable.count)))
        for id in recoverable + other { body.append(id) }
        return body
    }

    /// The File ID and stored name of a FileDesc body.
    static func fileDesc(_ body: Data) -> (id: Data, name: String) {
        let bytes = [UInt8](body)
        let name = bytes[56...].prefix { $0 != 0 }
        return (Data(bytes[0..<16]), String(decoding: name, as: UTF8.self))
    }
}
