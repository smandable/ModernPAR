import Foundation

@testable import ModernPARCore

/// Stands in for the Trash in session tests: swept files are moved into a scratch folder of
/// their own, removed with this object, so running the suite never fills the user's real
/// Trash with fixture copies.
@MainActor
final class ScratchTrash {
    let folder: URL

    init() {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("scratch-trash-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    /// The session's trash call: moves the file here under a unique name.
    var move: OperationSession.TrashItem {
        let folder = folder
        return { url in
            try FileManager.default.moveItem(
                at: url,
                to: folder.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)"))
        }
    }

    /// The names of the files swept here, without the unique prefix.
    var names: [String] {
        let items = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return items.map { String($0.split(separator: "-", maxSplits: 5).last ?? "") }.sorted()
    }
}
