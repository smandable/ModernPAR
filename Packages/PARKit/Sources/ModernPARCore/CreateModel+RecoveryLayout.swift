import Foundation

/// The build window's recovery-file preview (GitHub issue #2): what a create with the current
/// files and options writes, computed by `RecoveryFileLayout` without running the engine.
extension CreateModel {
    /// The members the engine will be given: empty files are left out (EmbeddedCreate skips
    /// them), and so are files whose size could not be read — they hold no blocks the preview
    /// could count, and the engine reports them when the create runs. Names are the paths the
    /// set records (relative to the root), which size the index's description packets.
    public var layoutSourceFiles: [RecoveryFileLayout.SourceFile] {
        items.filter { $0.sizeBytes > 0 }.map {
            RecoveryFileLayout.SourceFile(name: $0.relativePath, size: $0.sizeBytes)
        }
    }

    /// The PAR2 recovery files the current settings produce; nil before any file holding data
    /// has been added, or for a PAR1 window.
    public var recoveryLayout: Result<RecoveryFileLayout, RecoveryFileLayout.Problem>? {
        guard kind == .par2 else { return nil }
        let files = layoutSourceFiles
        guard !files.isEmpty else { return nil }
        return options.recoveryLayout(files: files)
    }

    /// The largest recovery file count the current set allows: one block per file. Before any
    /// file is added there is no limit to show yet, so the PAR2 block ceiling stands in.
    public var maximumRecoveryFileCount: Int {
        layoutSourceFiles.isEmpty ? CreateOptions.maxRecoveryBlocks : max(1, recoveryBlockCount)
    }

    /// The count the "Automatic" setting would produce for the current set — used to seed the
    /// field when the user switches to choosing a number. 0 before any file is added.
    public var automaticRecoveryFileCount: Int {
        var automatic = options
        automatic.recoveryFileCount = nil
        let files = layoutSourceFiles
        guard !files.isEmpty, case .success(let layout) = automatic.recoveryLayout(files: files)
        else { return 0 }
        return layout.volumes.count
    }
}

extension CreateModel {
    /// The preview's two lines: what the folder will gain ("7 recovery files, 1.2 MB to 76 MB
    /// (152 MB total)") and how the blocks are spread, plus the index file. nil when there is
    /// nothing to preview yet. Sizes are exact for the files as they are now.
    public var recoveryPreview: (summary: String, detail: String)? {
        guard let recoveryLayout else { return nil }
        switch recoveryLayout {
        case .success(let layout):
            return Self.previewLines(for: layout)
        case .failure(.tooManyFiles(let requested, let blocks)):
            return (
                "\(requested) files can’t be filled",
                "There \(blocks == 1 ? "is only 1 recovery block" : "are only \(blocks) recovery blocks") to share out."
            )
        case .failure:
            return ("Not possible with these settings", "")
        }
    }

    static func previewLines(for layout: RecoveryFileLayout) -> (summary: String, detail: String) {
        func bytes(_ value: UInt64) -> String {
            Int64(clamping: value).formatted(.byteCount(style: .file))
        }
        let index = "plus a \(bytes(layout.indexByteSize)) index file"
        let count = layout.volumes.count
        guard count > 0, let smallest = layout.smallestVolumeBytes,
            let largest = layout.largestVolumeBytes,
            let fewest = layout.fewestBlocksPerVolume, let most = layout.mostBlocksPerVolume
        else {
            return ("No recovery files", "Only the \(bytes(layout.indexByteSize)) index file")
        }
        let total = bytes(layout.totalVolumeBytes)
        let summary: String
        if count == 1 {
            summary = "1 recovery file, \(total)"
        } else if bytes(smallest) == bytes(largest) {
            summary = "\(count) recovery files of \(bytes(largest)) each (\(total) total)"
        } else {
            summary =
                "\(count) recovery files, \(bytes(smallest)) to \(bytes(largest)) (\(total) total)"
        }
        let blocks: String
        if fewest == most {
            blocks =
                count == 1
                ? "\(most) block\(most == 1 ? "" : "s")"
                : "\(most) block\(most == 1 ? "" : "s") each"
        } else {
            blocks = "\(fewest) to \(most) blocks each"
        }
        return (summary, "\(blocks), \(index)")
    }
}
