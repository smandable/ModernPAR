import Foundation

/// The recovery files a PAR2 create will write, worked out in advance for the build window's
/// preview. This mirrors par2cmdline-turbo 1.4.0 exactly — `ComputeRecoveryFileCount`
/// (libpar2.cpp) for the number of files, `Par2Creator::InitialiseOutputFiles`
/// (par2creator.cpp) for how many recovery blocks each file holds, how the files are named and
/// how many copies of the set's critical packets each one carries — so the file count, the
/// blocks per file, the names and the byte sizes all match what the engine writes. Nothing
/// runs the engine; Par2KitTests pins this against real creates.
public struct RecoveryFileLayout: Sendable, Equatable {
    /// The engine's three recovery-file schemes. The app offers `.limited` and `.uniform`, and
    /// an explicit file count always uses `.uniform` (like par2's `-n`); `.variable` is the
    /// engine's own default, mirrored here for completeness.
    public enum Scheme: Sendable, Equatable {
        /// Each file holds twice the blocks of the one before it (smallest first).
        case variable
        /// Like `.variable`, but no file holds more blocks than the largest source file has.
        case limited
        /// The blocks are shared out evenly; files differ by at most one block.
        case uniform
    }

    /// One source file as the engine records it: its size and the byte length of the name it
    /// stores (the path below the set's folder, UTF-8).
    public struct SourceFile: Sendable, Equatable {
        public var size: UInt64
        public var nameByteCount: Int

        public init(size: UInt64, nameByteCount: Int) {
            self.size = size
            self.nameByteCount = nameByteCount
        }

        public init(name: String, size: UInt64) {
            self.init(size: size, nameByteCount: name.utf8.count)
        }
    }

    /// One recovery volume, `<stem>.vol<firstBlock>+<blockCount>.par2`.
    public struct Volume: Sendable, Equatable {
        /// The exponent of the first recovery block in the file (the number after "vol").
        public var firstBlock: Int
        public var blockCount: Int
        public var byteSize: UInt64
        /// `.vol05+04.par2`: the engine zero-pads both numbers to the widest in the set.
        public var nameSuffix: String

        public func fileName(stem: String) -> String { stem + nameSuffix }
    }

    /// Why no layout can be made — each is a combination the engine refuses.
    public enum Problem: Error, Sendable, Equatable {
        /// No source file holds any data.
        case noSourceData
        /// The block size is zero or not a multiple of 4.
        case invalidBlockSize
        /// More files were asked for than there are recovery blocks to put in them (the
        /// engine's "Too many recovery files specified.").
        case tooManyFiles(requested: Int, recoveryBlocks: Int)
        /// A requested count below 1, or (for `.variable` only, which the app never sends with
        /// a count) above 31, where the engine's block arithmetic overflows.
        case invalidFileCount(Int)
        /// Two volumes would get the same name, and the engine refuses to overwrite the first
        /// with the second. Only `.variable` with an explicit count gets here: once the
        /// doubling runs out of blocks, every remaining volume is `vol<N>+0`.
        case conflictingFileNames
    }

    /// The recovery volumes in the order the engine writes them (by first block).
    public let volumes: [Volume]
    /// The index file `<stem>.par2`: one copy of the critical packets, no recovery blocks.
    public let indexByteSize: UInt64
    /// The block size the layout was computed for.
    public let blockSize: UInt64

    public var recoveryBlockCount: Int { volumes.reduce(0) { $0 + $1.blockCount } }
    public var totalVolumeBytes: UInt64 { volumes.reduce(0) { $0 + $1.byteSize } }
    public var smallestVolumeBytes: UInt64? { volumes.map(\.byteSize).min() }
    public var largestVolumeBytes: UInt64? { volumes.map(\.byteSize).max() }
    public var fewestBlocksPerVolume: Int? { volumes.map(\.blockCount).min() }
    public var mostBlocksPerVolume: Int? { volumes.map(\.blockCount).max() }

    /// The creator packet's text — par2creator.cpp writes `"Created by " X_PACKAGE " version "
    /// X_VERSION "."`. Its length is part of every file's size; Par2KitTests checks it against
    /// the engine's reported version so an engine bump cannot silently skew the preview.
    public static let creatorText = "Created by par2cmdline-turbo version 1.4.0."

    /// Plans the files for `files` (the members the engine will be given — the app leaves
    /// empty files out first) at `blockSize`, with `recoveryBlockCount` recovery blocks.
    /// `fileCount` nil means automatic. As in the engine, `.limited` decides its own count
    /// and ignores `fileCount`.
    public static func plan(
        files: [SourceFile],
        blockSize: UInt64,
        recoveryBlockCount: Int,
        scheme: Scheme,
        fileCount: Int? = nil
    ) -> Result<RecoveryFileLayout, Problem> {
        guard blockSize > 0, blockSize % 4 == 0 else { return .failure(.invalidBlockSize) }
        let blocksPerFile = files.map {
            RecoveryMath.sourceBlocks(fileSize: $0.size, sliceSize: blockSize)
        }
        guard blocksPerFile.contains(where: { $0 > 0 }) else { return .failure(.noSourceData) }
        let recoveryBlocks = max(0, recoveryBlockCount)

        // ComputeRecoveryFileCount.
        var count = 0
        if recoveryBlocks > 0 {
            switch scheme {
            case .variable, .uniform:
                if let requested = fileCount {
                    guard requested >= 1, scheme == .uniform || requested <= 31 else {
                        return .failure(.invalidFileCount(requested))
                    }
                    count = requested
                } else {
                    count = bitLength(recoveryBlocks)
                }
                if count > recoveryBlocks {
                    return .failure(.tooManyFiles(requested: count, recoveryBlocks: recoveryBlocks))
                }
            case .limited:
                let largest = blocksPerFile.max() ?? 1
                var whole = recoveryBlocks / largest
                whole = whole >= 1 ? whole - 1 : 0
                count = whole + bitLength(recoveryBlocks - whole * largest)
            }
        }

        // InitialiseOutputFiles: (first block, block count) per volume, plus the exponent the
        // index file is given (it only feeds the name padding below).
        var allocations = [(first: Int, count: Int)](repeating: (0, 0), count: count)
        var exponent = 0
        if count > 0 {
            switch scheme {
            case .uniform:
                let base = recoveryBlocks / count
                let remainder = recoveryBlocks % count
                for index in 0..<count {
                    allocations[index] = (exponent, index < remainder ? base + 1 : base)
                    exponent += allocations[index].count
                }
            case .variable:
                var low = 1
                var maxBlocks = (1 << count) - 1
                while maxBlocks < recoveryBlocks {
                    low <<= 1
                    maxBlocks <<= 1
                }
                var remaining = recoveryBlocks
                for index in 0..<count {
                    let number = min(low, remaining)
                    allocations[index] = (exponent, number)
                    exponent += number
                    remaining -= number
                    low <<= 1
                }
            case .limited:
                let largest = blocksPerFile.max() ?? 1
                var fileNumber = count
                var remaining = recoveryBlocks
                exponent = recoveryBlocks
                // Whole "largest file" volumes at the top...
                while remaining >= 2 * largest && fileNumber > 0 {
                    fileNumber -= 1
                    exponent -= largest
                    remaining -= largest
                    allocations[fileNumber] = (exponent, largest)
                }
                // ...and doubling ones below them.
                exponent = 0
                var number = 1
                for index in 0..<fileNumber {
                    let take = min(number, remaining)
                    allocations[index] = (exponent, take)
                    exponent += take
                    remaining -= take
                    number <<= 1
                }
            }
        }

        // File names: both numbers are zero-padded to the widest value across every file,
        // the index included.
        let widestFirst = max(exponent, allocations.map(\.first).max() ?? 0)
        let widestCount = allocations.map(\.count).max() ?? 0
        let firstDigits = String(widestFirst).count
        let countDigits = String(widestCount).count

        // Sizes. Critical packets: the main packet, then a description and a verification
        // (IFSC) packet per file; the creator packet is written once per file on top.
        let criticalBytes =
            UInt64(76 + 16 * files.count)
            + zip(files, blocksPerFile).reduce(UInt64(0)) { sum, entry in
                sum + UInt64(120 + paddedToFour(entry.0.nameByteCount)) + UInt64(80 + 20 * entry.1)
            }
        let creatorBytes = UInt64(64 + paddedToFour(creatorText.utf8.count))
        let recoveryPacketBytes = 68 + blockSize

        func fileBytes(blocks: Int) -> UInt64 {
            // A file with no recovery blocks gets one copy of the critical packets; one with
            // n blocks gets bitLength(n) copies, interleaved between its recovery packets.
            guard blocks > 0 else { return criticalBytes + creatorBytes }
            return UInt64(blocks) * recoveryPacketBytes + UInt64(bitLength(blocks)) * criticalBytes
                + creatorBytes
        }

        let volumes = allocations.map { allocation in
            Volume(
                firstBlock: allocation.first, blockCount: allocation.count,
                byteSize: fileBytes(blocks: allocation.count),
                nameSuffix:
                    ".vol\(zeroPadded(allocation.first, to: firstDigits))+\(zeroPadded(allocation.count, to: countDigits)).par2"
            )
        }
        guard Set(volumes.map(\.nameSuffix)).count == volumes.count else {
            return .failure(.conflictingFileNames)
        }
        return .success(
            RecoveryFileLayout(
                volumes: volumes, indexByteSize: fileBytes(blocks: 0), blockSize: blockSize))
    }

    /// The number of binary digits in `value` (0 for 0) — the engine's
    /// `for (t = n; t > 0; t >>= 1) count++` loop.
    static func bitLength(_ value: Int) -> Int {
        value > 0 ? Int.bitWidth - value.leadingZeroBitCount : 0
    }

    private static func paddedToFour(_ value: Int) -> Int { (value + 3) & ~3 }

    private static func zeroPadded(_ value: Int, to width: Int) -> String {
        let digits = String(value)
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }
}
