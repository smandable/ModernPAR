import ModernPARCore
import SwiftUI

/// The set facts strip above the file table: file count, total size, block size, source/recovery
/// block counts, redundancy. Painted by the native parser the instant a set is opened — before
/// any engine runs. (ROADMAP Phase 1 demoable milestone)
public struct SetHeader: View {
    // Named `parSet`, not `set` — `set` is the accessor keyword inside computed properties.
    let parSet: ParSet
    public init(set: ParSet) { self.parSet = set }

    /// One fact of the strip: its words on screen, its icon, and what VoiceOver says.
    struct Fact: Equatable {
        enum Kind { case kind, files, size, blockSize, source, recovery }
        let kind: Kind
        let text: String
        let systemImage: String
        let spoken: String
    }

    public var body: some View {
        let facts = Self.facts(for: parSet)
        // The whole strip when it fits; in a narrow window, the facts that matter most, and
        // at the narrowest those without their icons.
        ViewThatFits(in: .horizontal) {
            strip(facts, icons: true)
            strip(facts.filter { Self.compactKinds.contains($0.kind) }, icons: true)
            strip(facts.filter { Self.compactKinds.contains($0.kind) }, icons: false)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // Read as one line, whichever variant shows: "PAR2 set, 8 files, 1.3 MB in total, …".
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.spokenLine(facts))
        .help(Self.fullLine(facts))
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(.bar)
    }

    /// What a narrow window keeps: how many files, how big, and how much recovery data.
    static let compactKinds: [Fact.Kind] = [.files, .size, .recovery]

    private func strip(_ facts: [Fact], icons: Bool) -> some View {
        HStack(spacing: icons ? 16 : 10) {
            ForEach(facts, id: \.kind) { fact in
                if icons {
                    Label(fact.text, systemImage: fact.systemImage)
                        .labelStyle(.titleAndIcon)
                        .lineLimit(1)
                } else {
                    Text(fact.text).lineLimit(1)
                }
            }
        }
        .fixedSize()
    }

    /// The full line, for the tooltip: "PAR2 set · 5 files · 3.1 MB · 2 KB blocks · …".
    static func fullLine(_ facts: [Fact]) -> String {
        facts.map(\.text).joined(separator: " · ")
    }

    static func spokenLine(_ facts: [Fact]) -> String {
        facts.map(\.spoken).joined(separator: ", ")
    }

    /// The set's facts, counts grouped like every other number in the app ("2,002 source").
    static func facts(for parSet: ParSet) -> [Fact] {
        let kind = parSet.kind == .par2 ? "PAR2 set" : "PAR1 set"
        let files = Plural.count(parSet.files.count, "file")
        let size = totalSize(of: parSet)
        var facts = [
            Fact(kind: .kind, text: kind, systemImage: "shield.lefthalf.filled", spoken: kind),
            Fact(kind: .files, text: files, systemImage: "doc", spoken: files),
            Fact(kind: .size, text: size, systemImage: "externaldrive", spoken: "\(size) in total"),
        ]
        guard parSet.kind == .par2 else { return facts }
        let blockSize = parSet.sliceSizeBytes.formatted(.byteCount(style: .file))
        let source = parSet.sourceBlockCount.formatted()
        facts.append(
            Fact(
                kind: .blockSize, text: "\(blockSize) blocks", systemImage: "square.grid.3x3",
                spoken: "Block size \(blockSize)"))
        facts.append(
            Fact(
                kind: .source, text: "\(source) source", systemImage: "square.stack.3d.up",
                spoken: Plural.count(parSet.sourceBlockCount, "source block")))
        facts.append(recoveryFact(for: parSet))
        return facts
    }

    /// Until the set has been read with its folder in reach, its recovery volumes have not
    /// been seen: a dash, not a 0 that reads as "no recovery data".
    private static func recoveryFact(for parSet: ParSet) -> Fact {
        guard parSet.recoveryCountKnown else {
            return Fact(
                kind: .recovery, text: "— recovery", systemImage: "cross.case",
                spoken: "Recovery blocks not counted yet")
        }
        let blocks = parSet.recoveryBlocksAvailable
        let redundancy = redundancy(of: parSet)
        return Fact(
            kind: .recovery, text: "\(blocks.formatted()) recovery (\(redundancy))",
            systemImage: "cross.case",
            spoken: "\(Plural.count(blocks, "recovery block")), \(redundancy) redundancy")
    }

    private static func totalSize(of parSet: ParSet) -> String {
        // Saturating sum: sizes come from untrusted packet data; a checked `+` would let a
        // crafted set crash the app during header render.
        parSet.files.reduce(UInt64(0)) { sum, file in
            let (next, overflow) = sum.addingReportingOverflow(file.sizeBytes)
            return overflow ? UInt64.max : next
        }
        .formatted(.byteCount(style: .file))
    }

    private static func redundancy(of parSet: ParSet) -> String {
        let percent = RecoveryMath.redundancyPercent(
            sourceBlocks: parSet.sourceBlockCount,
            recoveryBlocks: parSet.recoveryBlocksAvailable)
        return percent.formatted(.number.precision(.fractionLength(0...1))) + "%"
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
            fact(Plural.count(fileCount, "file"), systemImage: "doc")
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
