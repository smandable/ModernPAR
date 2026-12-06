import Foundation
import ModernPARCore
import Par2Cxx
import Testing

@testable import Par2Kit

/// The engine's own containment (vendor patch 20), checked straight through the shim
/// with no app-side vet: what the engine does if the app's checks are ever bypassed, or if the
/// folder changes after they ran.
struct EngineContainmentPatchTests {

    /// Collects engine lines, and runs `beforeTargets` from the target-vet hook: after the
    /// engine has worked out its targets, before it opens any of them.
    final class Run: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []
        let beforeTargets: (@Sendable () -> Void)?

        init(beforeTargets: (@Sendable () -> Void)? = nil) {
            self.beforeTargets = beforeTargets
        }

        func append(_ line: String) {
            lock.lock()
            storage.append(line)
            lock.unlock()
        }

        var lines: [String] {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    private func shim(anchor: URL, repair: Bool, run: Run) async -> Par2ShimResult {
        await withCheckedContinuation { done in
            Thread {
                let context = Unmanaged.passUnretained(run).toOpaque()
                let result = par2shim_repair_vetted(
                    anchor.path, nil, nil, 0, 0, 0, repair ? 1 : 0,
                    { context, line, _ in
                        guard let context, let line else { return }
                        Unmanaged<Run>.fromOpaque(context).takeUnretainedValue()
                            .append(String(cString: line))
                    }, context, nil, nil,
                    { context, _, _, _ in
                        guard let context else { return 0 }
                        Unmanaged<Run>.fromOpaque(context).takeUnretainedValue()
                            .beforeTargets?()
                        return 0
                    }, context)
                done.resume(returning: result)
            }.start()
        }
    }

    private func scratch(_ tag: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(tag)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func random(_ count: Int) -> Data {
        Data((0..<count).map { _ in UInt8.random(in: .min ... .max) })
    }

    private func contents(_ folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    /// A set in `<root>/set` over `a.bin` and each of `members` (paths below the set folder),
    /// with an empty `<root>/outside` beside it.
    private func stage(_ tag: String, members: [String]) throws -> (
        root: URL, folder: URL, outside: URL, par: URL
    ) {
        let root = try scratch(tag)
        let folder = root.appendingPathComponent("set")
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        var files: [URL] = []
        for name in ["a.bin"] + members {
            let url = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try random(name == "a.bin" ? 40_000 : 20_000).write(to: url)
            files.append(url)
        }
        let par = folder.appendingPathComponent("set.par2")
        try Par2Create.createSet(
            parFile: par, files: files, blockSize: 4096, recoveryBlockCount: 20)
        return (root, folder, outside, par)
    }

    // MARK: - Patch 20: names that are not plain paths

    @Test(arguments: ["sub/..", ".", "sub/./b.bin", "sub//b.bin"])
    func aNameThatIsNotAPlainPathIsRefusedByTheEngine(name: String) async throws {
        let staged = try stage("dot-name", members: ["b.bin"])
        defer { try? FileManager.default.removeItem(at: staged.root) }
        try FileManager.default.createDirectory(
            at: staged.folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Par2Surgery.rewrite(folder: staged.folder) { packet in
            guard packet.type == Par2Surgery.fileDescType,
                Par2Surgery.fileDesc(packet.body).name == "b.bin"
            else { return [packet] }
            var body = Data(packet.body.prefix(56))
            body.append(Data(name.utf8))
            return [Par2Surgery.Packet(type: packet.type, body: body)]
        }
        try FileManager.default.removeItem(at: staged.folder.appendingPathComponent("b.bin"))
        let before = try contents(staged.folder)

        let run = Run()
        let result = await shim(anchor: staged.par, repair: true, run: run)
        #expect(result == PAR2SHIM_LOGIC_ERROR)
        #expect(run.lines.contains { $0.contains("which is not a plain path") })
        #expect(!run.lines.contains { $0.hasPrefix("Target: ") })
        #expect(try contents(staged.folder) == before)
        #expect(try contents(staged.root) == ["outside", "set"])
    }
}
