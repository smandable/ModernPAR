import Foundation

@testable import ArchiveKit

/// A Trash for tests: moves each item into a temporary folder of its own and remembers its
/// name, so no test ever puts anything in the user's real Trash. The folder goes when the
/// last extractor holding this trash does.
final class ScratchTrash: @unchecked Sendable {
    let folder: URL
    private let lock = NSLock()
    private var names: [String] = []

    init() {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("archivekit-trash-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    var trash: ExtractTrash {
        ExtractTrash { [self] url in
            let slot = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: slot, withIntermediateDirectories: false)
            let landed = slot.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: landed)
            lock.withLock { names.append(url.lastPathComponent) }
            return landed
        }
    }

    /// Names of everything moved here, in order.
    var trashedNames: [String] {
        lock.withLock { names }
    }
}

extension ExtractTrash {
    /// A Trash that refuses every item, as on a volume that has none.
    static let unavailable = ExtractTrash { _ in
        throw CocoaError(.featureUnsupported)
    }
}
