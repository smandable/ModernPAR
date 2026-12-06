import ModernPARCore
import SwiftUI

/// The set facts strip above the file table: file count, total size, block size, source/recovery
/// block counts, redundancy. Painted by the native parser the instant a set is opened — before
/// any engine runs. (ROADMAP Phase 1 demoable milestone)
public struct SetHeader: View {
    // Named `parSet`, not `set` — `set` is the accessor keyword inside computed properties.
    let parSet: ParSet
    public init(set: ParSet) { self.parSet = set }

    public var body: some View {
        HStack(spacing: 16) {
            fact(
                parSet.kind == .par2 ? "PAR2 set" : "PAR1 set",
                systemImage: "shield.lefthalf.filled")
            fact(
                "\(parSet.files.count) file\(parSet.files.count == 1 ? "" : "s")",
                systemImage: "doc")
            fact(totalSize, systemImage: "externaldrive", spoken: "\(totalSize) in total")
            if parSet.kind == .par2 {
                let blockSize = parSet.sliceSizeBytes.formatted(.byteCount(style: .file))
                fact(
                    "\(blockSize) blocks", systemImage: "square.grid.3x3",
                    spoken: "Block size \(blockSize)")
                fact(
                    "\(parSet.sourceBlockCount) source", systemImage: "square.stack.3d.up",
                    spoken: "\(parSet.sourceBlockCount) source blocks")
                recoveryFact
            }
            Spacer()
        }
        // Read as one line: "PAR2 set, 8 files, 1.3 MB in total, …".
        .accessibilityElement(children: .combine)
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(.bar)
    }

    /// Until the set has been read with its folder in reach, its recovery volumes have not
    /// been seen: a dash, not a 0 that reads as "no recovery data".
    private var recoveryFact: some View {
        let known = parSet.recoveryCountKnown
        let blocks = parSet.recoveryBlocksAvailable
        return fact(
            known ? "\(blocks) recovery (\(redundancy))" : "— recovery",
            systemImage: "cross.case",
            spoken: known
                ? "\(blocks) recovery blocks, \(redundancy) redundancy"
                : "Recovery blocks not counted yet")
    }

    private var totalSize: String {
        // Saturating sum: sizes come from untrusted packet data; a checked `+` would let a
        // crafted set crash the app during header render.
        parSet.files.reduce(UInt64(0)) { sum, file in
            let (next, overflow) = sum.addingReportingOverflow(file.sizeBytes)
            return overflow ? UInt64.max : next
        }
        .formatted(.byteCount(style: .file))
    }

    private var redundancy: String {
        let percent = RecoveryMath.redundancyPercent(
            sourceBlocks: parSet.sourceBlockCount,
            recoveryBlocks: parSet.recoveryBlocksAvailable)
        return percent.formatted(.number.precision(.fractionLength(0...1))) + "%"
    }

    /// `spoken` replaces the terse on-screen wording for VoiceOver ("84 source" → "84 source
    /// blocks").
    private func fact(_ text: String, systemImage: String, spoken: String? = nil) -> some View {
        Label(text, systemImage: systemImage)
            .labelStyle(.titleAndIcon)
            .lineLimit(1)
            .accessibilityLabel(spoken ?? text)
    }
}

/// The facts strip for a checksum file (SFV, MD5): what it is, how many files it lists, and
/// their total size once a check has looked them up. It carries no recovery data, which the
/// strip says, so nobody looks for a Repair button.
public struct ChecksumHeader: View {
    let format: ChecksumFormat
    let fileCount: Int
    /// Summed once by the session (`rosterBytes`), so a status change does not re-add every
    /// row here.
    let totalBytes: UInt64
    /// Lines of the checksum file that are not entries, comments or blank: shown here, so the
    /// reason a check cannot end all correct is on screen without the output pane.
    let linesNotUnderstood: Int
    /// The file a symlinked checksum file points to: its folder is the one checked, which
    /// the strip says, since it is not the folder of the name the user opened.
    let linkedFile: URL?
    public init(
        format: ChecksumFormat, fileCount: Int, totalBytes: UInt64, linesNotUnderstood: Int = 0,
        linkedFile: URL? = nil
    ) {
        self.format = format
        self.fileCount = fileCount
        self.totalBytes = totalBytes
        self.linesNotUnderstood = linesNotUnderstood
        self.linkedFile = linkedFile
    }

    /// The link fact: where the list really is, and that the files beside it are checked.
    static func linkFact(for file: URL) -> String {
        let path = (file.path as NSString).abbreviatingWithTildeInPath
        return "Link to \(path): files beside it are checked"
    }

    public var body: some View {
        HStack(spacing: 16) {
            fact(format.displayName, systemImage: "number")
            fact("\(fileCount) file\(fileCount == 1 ? "" : "s")", systemImage: "doc")
            if totalBytes > 0 {
                let total = totalBytes.formatted(.byteCount(style: .file))
                fact(total, systemImage: "externaldrive", spoken: "\(total) in total")
            }
            if linesNotUnderstood > 0 {
                fact(
                    linesNotUnderstood == 1
                        ? "1 line not understood"
                        : "\(linesNotUnderstood.formatted()) lines not understood",
                    systemImage: "exclamationmark.triangle")
            }
            if let linkedFile {
                fact(Self.linkFact(for: linkedFile), systemImage: "arrow.turn.up.right")
                    .truncationMode(.middle)
                    .help(linkedFile.path)
            }
            fact("Verify only, no recovery data", systemImage: "checkmark.shield")
            Spacer()
        }
        .accessibilityElement(children: .combine)
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(.bar)
    }

    private func fact(_ text: String, systemImage: String, spoken: String? = nil) -> some View {
        Label(text, systemImage: systemImage)
            .labelStyle(.titleAndIcon)
            .lineLimit(1)
            .accessibilityLabel(spoken ?? text)
    }
}
