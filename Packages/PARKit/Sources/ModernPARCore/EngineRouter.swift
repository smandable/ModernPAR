import Foundation

/// Dispatches a verify/repair route to the PAR2 engine, the native PAR1 engine or the
/// checksum-file engine by the anchor file's form — the call sites keep injecting ONE
/// `PAR2Engine`, exactly as before Phase 8. The anchor's extension is authoritative: `.par2`
/// is PAR2; `.par`/`.pNN`/`.qNN` are PAR1; `.sfv`/`.md5` are checksum files (the session's
/// `anchorFile(for:)` only ever anchors on these).
public struct EngineRouter: PAR2Engine, Sendable {
    private let par2: any PAR2Engine
    private let par1: any PAR2Engine
    private let checksums: any PAR2Engine

    public init(
        par2: any PAR2Engine, par1: any PAR2Engine, checksums: any PAR2Engine = ChecksumEngine()
    ) {
        self.par2 = par2
        self.par1 = par1
        self.checksums = checksums
    }

    public func run(_ route: SessionRoute) -> AsyncStream<EngineEvent> {
        let ext = anchorExtension(route)
        if ChecksumFormat(fileExtension: ext) != nil { return checksums.run(route) }
        return isPar1Extension(ext) ? par1.run(route) : par2.run(route)
    }

    /// Peeks at the anchor bookmark's filename. The scope started by resolution is balanced
    /// immediately — the chosen engine resolves its own access.
    private func anchorExtension(_ route: SessionRoute) -> String {
        guard let data = route.anchorBookmark, let resolved = try? ScopedAccess.resolve(data)
        else { return "" }
        if resolved.didStart { resolved.url.stopAccessingSecurityScopedResource() }
        return resolved.url.pathExtension.lowercased()
    }

    private func isPar1Extension(_ ext: String) -> Bool {
        if ext == "par" { return true }
        guard ext.count == 3, let first = ext.first, first == "p" || first == "q" else {
            return false
        }
        return ext.dropFirst().allSatisfy(\.isNumber)
    }
}
