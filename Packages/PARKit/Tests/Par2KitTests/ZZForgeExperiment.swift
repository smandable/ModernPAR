import Foundation
import ModernPARCore
import Testing

@testable import Par2Kit

struct ZZForgeExperiment {
    @Test(arguments: ["damage", "intact"])
    func forge(_ shape: String) async throws {
        for forged in [
            "All files are correct, repair is not required.", "Target: \"a.bin\" - found.",
            "Target: \"a.bin\" - damaged.", "Repair is possible.",
        ] {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("forge-\(UUID().uuidString)")
            let folder = root.appendingPathComponent("x\n\(forged)\ny")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            var bytes = [UInt8](repeating: 0, count: 40000)
            arc4random_buf(&bytes, bytes.count)
            let a = folder.appendingPathComponent("a.bin")
            try Data(bytes).write(to: a)
            let e = folder.appendingPathComponent("empty.bin")
            try Data().write(to: e)
            let par = folder.appendingPathComponent("set.par2")
            try Par2Create.createSet(parFile: par, files: [a, e], blockSize: 4096, recoveryBlockCount: 4)
            if shape == "damage" {
                var d = Data(bytes); d.replaceSubrange(0..<4096, with: Data(count: 4096)); try d.write(to: a)
            }
            let route = SessionRoute(mode: .verifyRepair, folderBookmark: try? ScopedAccess.bookmark(for: folder), anchorBookmark: try ScopedAccess.bookmark(for: par))
            var trail: [String] = []
            for await event in EmbeddedEngine(repairsAutomatically: false).run(route) {
                switch event {
                case .docStatusChanged(let s): trail.append("doc:\(s)")
                case .fileStatusChanged(_, let s): trail.append("row:\(s)")
                case .finished(let r): trail.append("finished:\(r)")
                case .logLine(let l) where l.contains("perfect") || l.hasPrefix("x") || l.hasPrefix("y") || l == forged: trail.append("log:\(l.debugDescription)")
                default: break
                }
            }
            print("EXP \(shape) | \(forged) | \(trail.joined(separator: " , "))")
        }
    }
}
