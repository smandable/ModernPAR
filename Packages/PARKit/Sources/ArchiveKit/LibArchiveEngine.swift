import CLibArchive
import Foundation
import ModernPARCore

/// The archive formats ModernPAR reads through the SYSTEM libarchive (CLibArchive — BSD).
/// Each run enables exactly one reader, never `support_format_all`, so a `.zip` is only ever
/// read as zip and a `.7z` only as 7z. (libarchive is deliberately NEVER in the RAR path —
/// encrypted RAR must hit UnRAR.)
enum LibArchiveFormat: Sendable, Equatable {
    /// Store/deflate/LZMA/ZSTD, Zip64, ZipCrypto and WinZip AES decryption.
    case zip
    /// LZMA, LZMA2, BZip2, Deflate, PPMd and copy, with the BCJ/BCJ2/ARM/ARM64/PPC/SPARC/IA64
    /// and Delta filters, solid or not, single file or `name.7z.001` splits. 7z encryption
    /// (AES-256, data or headers) is NOT supported by libarchive: such archives are refused up
    /// front, before anything is unpacked.
    case sevenZip

    var displayName: String {
        switch self {
        case .zip: return "Zip"
        case .sevenZip: return "7z"
        }
    }

    var notValidMessage: String {
        switch self {
        case .zip: return "This is not a valid zip archive."
        case .sevenZip: return "This is not a valid 7z archive."
        }
    }

    func enableReader(_ a: OpaquePointer) {
        switch self {
        case .zip: archive_read_support_format_zip(a)
        case .sevenZip: archive_read_support_format_7zip(a)
        }
        archive_read_support_filter_all(a)
    }
}

/// Extraction through the system libarchive, shared by `ZipExtractor` and `SevenZipExtractor`.
/// (ARCHITECTURE.md §1.4; ROADMAP Phase 5, 7z in v1.3.)
///
/// Same shape and contracts as `RARExtractor`: hot stream, a private serial queue per format,
/// cooperative cancellation, two passes (list → staged extract), shared placement/conflict
/// machinery and commit gate, prompt-once password via `PasswordBroker` (zip only), and
/// placement skipped for wrong-password runs.
enum LibArchiveEngine {
    static func extract(
        format: LibArchiveFormat,
        on queue: DispatchQueue,
        _ archive: SessionRoute,
        options: ExtractOptions,
        password: any PasswordProvider,
        conflicts: any ConflictResolver,
        trash: ExtractTrash
    ) -> AsyncStream<EngineEvent> {
        AsyncStream { continuation in
            let token = ExtractCancelToken(gate: options.commitGate)
            continuation.onTermination = { _ in token.cancel() }
            queue.async {
                EngineDrainRegistry.shared.enter()
                defer { EngineDrainRegistry.shared.leave() }
                execute(
                    format: format, route: archive, options: options, password: password,
                    conflicts: conflicts, trash: trash, token: token,
                    continuation: continuation)
                continuation.finish()
            }
        }
    }

    /// Engine code for archives libarchive can read but not decode: encrypted 7z, or a 7z
    /// compression method it does not implement. Distinct from 12 (damaged) so neither ever
    /// reads as "the archive is damaged".
    static let unsupportedCode: Int32 = 24

    static let sevenZipEncryptedMessage =
        "This 7z archive is encrypted, and ModernPAR cannot extract encrypted 7z archives (the macOS archive library it uses does not support 7z encryption). Nothing was extracted. Use an archive tool that supports encrypted 7z files."

    // MARK: - Blocking engine drive (engine queue)

    private struct ListedEntry {
        /// 1-based header position; the extract pass counts headers the same way, so rows
        /// are found by position — two entries can share a name, or have names Swift
        /// compares as equal (NFC / NFD) while the archive holds different bytes.
        var position: Int
        var name: String
        var unpackedSize: UInt64
        var isDirectory: Bool
        var isEncrypted: Bool
    }

    private struct Listing {
        var entries: [ListedEntry] = []
        var hostile: [String] = []
        /// Entries whose name libarchive could not convert (a 7z name that is not valid
        /// UTF-16). They get no row and are skipped — reported, never dropped silently.
        var unnamed = 0
        var unnamedEncrypted = 0
    }

    private static func execute(
        format: LibArchiveFormat,
        route: SessionRoute,
        options: ExtractOptions,
        password: any PasswordProvider,
        conflicts: any ConflictResolver,
        trash: ExtractTrash,
        token: ExtractCancelToken,
        continuation: AsyncStream<EngineEvent>.Continuation
    ) {
        let destination = options.destination
        let keepBroken = options.keepBrokenFiles
        guard route.mode == .extractArchive else {
            continuation.yield(.finished(.failure(.notImplemented)))
            return
        }

        var scopeStops: [URL] = []
        defer { for url in scopeStops { url.stopAccessingSecurityScopedResource() } }
        if let data = route.folderBookmark, let folder = try? ScopedAccess.resolve(data),
            folder.didStart
        {
            scopeStops.append(folder.url)
        }
        var anchor: URL?
        if let data = route.anchorBookmark, let resolved = try? ScopedAccess.resolve(data) {
            anchor = resolved.url
            if resolved.didStart { scopeStops.append(resolved.url) }
        }
        guard let anchor else {
            continuation.yield(
                .finished(.failure(.launchFailed("session has no archive bookmark"))))
            return
        }

        // The archive's files: the anchor itself, or for a split 7z every volume in order.
        let volumes: [URL]
        switch format {
        case .zip:
            volumes = [anchor]
        case .sevenZip:
            switch SevenZipVolumes.resolve(anchor: anchor) {
            case .success(let resolved):
                volumes = resolved.volumes
                for line in resolved.notes { continuation.yield(.logLine(line)) }
            case .failure(let error):
                yieldExtractFailure(error, continuation: continuation)
                return
            }
        }
        let firstVolume = volumes[0]

        let destFolder: URL
        switch destination {
        case .besideArchive:
            destFolder = firstVolume.deletingLastPathComponent()
        case .fixed(let bookmark):
            // Same stale-bookmark contract as RARExtractor: a moved/trashed fixed
            // destination degrades to beside-the-archive, visibly. (Phase 7 review)
            if let resolved = try? ScopedAccess.resolve(bookmark), !resolved.isStale {
                if resolved.didStart { scopeStops.append(resolved.url) }
                destFolder = resolved.url
            } else {
                continuation.yield(
                    .logLine(
                        "The configured destination folder is unavailable or has moved — extracting beside the archive instead."
                    ))
                destFolder = firstVolume.deletingLastPathComponent()
            }
        case .ask:
            continuation.yield(
                .finished(
                    .failure(.launchFailed("destination must be chosen before extraction starts"))))
            return
        }

        let archiveBase =
            format == .sevenZip
            ? SevenZipVolumes.baseName(for: firstVolume) : RARVolumes.baseName(for: anchor)
        let broker = PasswordBroker(provider: password, token: token, archiveName: archiveBase)

        // ── Pass 1: list (zip names/sizes are never encrypted; 7z header encryption is
        // detected here, before anything is unpacked) ──────────────────────────────────────
        let listing: Listing
        switch listEntries(format: format, volumes: volumes, token: token) {
        case .failure(let error):
            yieldExtractFailure(
                token.isCancelled ? .cancelled : error, continuation: continuation)
            return
        case .success(let result):
            listing = result
        }

        let files = listing.entries.filter { !$0.isDirectory }
        let encryptedCount = files.filter(\.isEncrypted).count + listing.unnamedEncrypted
        // libarchive cannot decrypt 7z at all: refuse before staging, so there is never
        // partial output nor a misleading "damaged" verdict, and no pointless password prompt.
        if format == .sevenZip, encryptedCount > 0 {
            continuation.yield(
                .logLine(
                    "7z archive: \(encryptedCount) of \(files.count + listing.unnamed) file(s) are encrypted."
                ))
            yieldExtractFailure(
                .engine(code: unsupportedCode, message: sevenZipEncryptedMessage),
                continuation: continuation)
            return
        }

        let rows = files.map { FileEntry(name: $0.name, sizeBytes: $0.unpackedSize) }
        var rowsByIndex: [Int: ExtractRowRef] = [:]
        for (entry, row) in zip(files, rows) {
            rowsByIndex[entry.position] = ExtractRowRef(id: row.id, name: row.name)
        }
        let totalBytes = files.reduce(UInt64(0)) { total, file in
            let (sum, overflow) = total.addingReportingOverflow(file.unpackedSize)
            return overflow ? UInt64.max : sum
        }

        continuation.yield(.scanningStarted(totalFiles: rows.count))
        continuation.yield(.filesDiscovered(rows))
        continuation.yield(.docStatusChanged(.extracting))
        let size = ByteCountFormatter.string(
            fromByteCount: Int64(clamping: totalBytes), countStyle: .file)
        let volumeNote = volumes.count > 1 ? " in \(volumes.count) volumes" : ""
        continuation.yield(
            .logLine(
                "\(format.displayName) archive: \(rows.count) file(s), \(size)\(volumeNote)\(encryptedCount > 0 ? " (\(encryptedCount) encrypted)" : "") — \(String(cString: archive_version_string()))"
            ))
        for name in listing.hostile {
            continuation.yield(
                .logLine("Refusing entry \"\(name)\" (path escapes the destination)."))
        }

        // ── Pass 2: extract into staging ────────────────────────────────────────────────
        ExtractPlacement.sweepStaleStaging(in: destFolder)
        let staging: URL
        do {
            staging = try ExtractPlacement.makeStaging(in: destFolder)
        } catch {
            yieldExtractFailure(
                .engine(
                    code: 16,
                    message:
                        "Could not create a working folder in \(destFolder.lastPathComponent): \(error.localizedDescription)"
                ), continuation: continuation)
            return
        }
        defer { ExtractPlacement.discardStaging(staging) }

        // ZipCrypto's 1-byte verifier means a wrong password CAN slip through to a CRC
        // failure — same shape as legacy RAR, so encrypted names feed the same heuristic.
        // Rows are found by position only (no name map), see `ListedEntry.position`.
        let bridge = ExtractBridge(
            continuation: continuation, idsByName: [:], legacyEncryptedNames: [],
            totalBytes: totalBytes, broker: broker, token: token, rowsByIndex: rowsByIndex,
            legacyEncryptedIndices: Set(files.filter(\.isEncrypted).map(\.position)))

        let result = extractEntries(
            format: format, volumes: volumes, into: staging, keepBroken: keepBroken,
            namesInArchive: namesInArchive(listing.entries), bridge: bridge, token: token)
        bridge.endOpenEntries(
            stoppedByUser: token.isCancelled || result == .cancelled || result == .passwordNeeded)

        // ── Terminal handling (mirrors RARExtractor) ────────────────────────────────────
        let aborted = token.isCancelled || result == .cancelled || result == .passwordNeeded
        let completedLoop = result == nil || result == .perFileFailures
        let terminalError: EngineError? = {
            if token.isCancelled { return .cancelled }
            guard let result else { return nil }
            switch result {
            case .cancelled: return .cancelled
            case .passwordNeeded: return .passwordNeeded
            case .badPassword: return .badPassword
            case .perFileFailures:
                if broker.wasConsulted && bridge.failuresLookLikeWrongPassword {
                    return .badPassword
                }
                return .engine(
                    code: 12, message: "The archive data is damaged (checksum failure).")
            case .fatal(let message), .writeFailed(let message):
                return .engine(code: 12, message: message)
            case .unsupported(let message):
                return .engine(code: unsupportedCode, message: message)
            }
        }()
        // An archive that stops being readable part-way (cut short, damaged further on, a
        // later 7z folder in a method libarchive lacks) still delivers the files finished
        // before that point, and the run reads as failed. A destination write error does
        // not: the disk is the problem, not the archive.
        let stoppedWhileReading: Bool = {
            switch result {
            case .fatal, .unsupported: return bridge.succeeded > 0
            default: return false
            }
        }()
        let placementAllowed =
            !aborted && (completedLoop || stoppedWhileReading) && terminalError != .badPassword

        if placementAllowed {
            let reserved = Set(volumes.map { $0.standardizedFileURL.path.lowercased() })
            switch ExtractPlacement.place(
                staging: staging, destFolder: destFolder, fallbackName: archiveBase,
                archiveVolumes: volumes,
                isReservedTarget: { reserved.contains($0.standardizedFileURL.path.lowercased()) },
                conflicts: ConflictBroker(resolver: conflicts, token: token),
                trash: trash,
                commit: { token.commit() },
                continuation: continuation)
            {
            case .placed(let url):
                continuation.yield(.extractionPlaced(url))
                continuation.yield(.logLine("Extracted to \(url.path)"))
                if bridge.skipped > 0 {
                    continuation.yield(
                        .logLine(
                            "\(bridge.skipped) entr\(bridge.skipped == 1 ? "y" : "ies") skipped."
                        ))
                }
                if let terminalError {
                    continuation.yield(
                        .logLine(
                            "Extracted \(bridge.succeeded) of \(rows.count) file(s); \(bridge.failed) failed."
                        ))
                    if stoppedWhileReading {
                        continuation.yield(
                            .logLine(
                                "The archive could not be read past that point; the files extracted before it were kept."
                            ))
                    }
                    yieldExtractFailure(terminalError, continuation: continuation)
                } else {
                    // Skipped entries (unsafe links) leave the run green but PARTIAL — the
                    // archive is still the only copy of what was skipped.
                    continuation.yield(.docStatusChanged(.extractedSuccessfully))
                    continuation.yield(
                        .finished(
                            .success(
                                OperationSummary(
                                    payloadFullyDelivered: bridge.skipped == 0
                                        && bridge.failed == 0))))
                }
                return
            case .cancelledByUser:
                continuation.yield(.logLine("Extraction cancelled at the destination conflict."))
                bridge.withdrawUndelivered()
                continuation.yield(.finished(.failure(.cancelled)))
                return
            case .cancelledBeforePlacing:
                continuation.yield(.logLine("Extraction cancelled."))
                bridge.withdrawUndelivered()
                continuation.yield(.finished(.failure(.cancelled)))
                return
            case .nothingToPlace:
                if terminalError == nil {
                    continuation.yield(.docStatusChanged(.extractedSuccessfully))
                    continuation.yield(.logLine("The archive contained no extractable files."))
                    continuation.yield(.finished(.success(OperationSummary())))
                    return
                }
            case .failed(let message):
                bridge.withdrawUndelivered()
                yieldExtractFailure(
                    .engine(code: 19, message: message), continuation: continuation)
                return
            }
        }

        // Not placed (a wrong password, a cancel, a fatal error, or nothing staged after a
        // failure): the staging folder goes with this scope, so nothing was delivered.
        bridge.withdrawUndelivered()
        yieldExtractFailure(
            terminalError ?? .engine(code: 21, message: "Extraction ended unexpectedly."),
            continuation: continuation)
    }

    // MARK: - libarchive passes

    /// Terminal outcomes of the extract loop; nil result means clean success.
    private enum LoopResult: Equatable {
        case cancelled
        case passwordNeeded
        case badPassword
        case perFileFailures
        /// The archive cannot be read any further (damaged, cut short).
        case fatal(String)
        /// Readable but not decodable here (encrypted 7z, an unimplemented 7z method).
        case unsupported(String)
        /// The destination refused a write: nothing of this run is placed.
        case writeFailed(String)
    }

    /// Opens `a` on the archive's volumes: one file, or a split 7z read as one stream
    /// (libarchive seeks across the pieces itself).
    private static func open(_ a: OpaquePointer, volumes: [URL]) -> Int32 {
        if volumes.count == 1 {
            return archive_read_open_filename(a, volumes[0].path, 1 << 16)
        }
        // libarchive copies each name into its own client data, so the C strings only have
        // to outlive the call.
        let paths = volumes.map { strdup($0.path) }
        defer { for path in paths { free(path) } }
        var array: [UnsafePointer<CChar>?] = paths.map { $0.map { UnsafePointer($0) } }
        array.append(nil)
        return array.withUnsafeMutableBufferPointer { buffer in
            archive_read_open_filenames(a, buffer.baseAddress, 1 << 16)
        }
    }

    private static func listEntries(
        format: LibArchiveFormat, volumes: [URL], token: ExtractCancelToken
    ) -> Result<Listing, EngineError> {
        guard let a = archive_read_new() else {
            return .failure(.engine(code: 21, message: "libarchive initialization failed."))
        }
        defer { archive_read_free(a) }
        format.enableReader(a)
        guard open(a, volumes: volumes) == ARCHIVE_OK else {
            return .failure(.engine(code: 13, message: format.notValidMessage))
        }
        var listing = Listing()
        var position = 0
        var entry: OpaquePointer?
        while true {
            if token.isCancelled { return .failure(.cancelled) }
            let r = archive_read_next_header(a, &entry)
            if r == ARCHIVE_EOF { return .success(listing) }
            if r == ARCHIVE_FATAL {
                // An encrypted 7z header fails here ("The archive header is encrypted…").
                if format == .sevenZip, archive_read_has_encrypted_entries(a) == 1 {
                    return .failure(
                        .engine(code: unsupportedCode, message: sevenZipEncryptedMessage))
                }
                // A zip cut short (a download that stopped) is read as a stream, so the
                // listing fails where the cut is. The entries before it are listed and the
                // extract pass delivers them before failing at the same point. (A 7z keeps
                // its header at the end: failing here means there is nothing to go on.)
                if format == .zip, !listing.entries.isEmpty || !listing.hostile.isEmpty {
                    return .success(listing)
                }
                // A header packed with a method libarchive lacks fails here too: the code
                // must say "unsupported" like the message does, never "damaged".
                let failure = failureMessage(from: a, format: format)
                return .failure(
                    .engine(code: failure.unsupported ? unsupportedCode : 12, message: failure.text)
                )
            }
            guard r == ARCHIVE_OK || r == ARCHIVE_WARN, let entry else { continue }
            position += 1
            let isEncrypted = archive_entry_is_data_encrypted(entry) != 0
            guard let rawName = entryName(entry) else {
                listing.unnamed += 1
                // Still counts toward the up-front 7z encryption refusal.
                if isEncrypted { listing.unnamedEncrypted += 1 }
                continue
            }
            let isDirectory = entryIsDirectory(entry) || rawName.hasSuffix("/")
            if isRootEntry(rawName, isDirectory: isDirectory) { continue }
            guard let safeName = safeRelativePath(rawName) else {
                listing.hostile.append(rawName)
                continue
            }
            let declared = archive_entry_size(entry)
            listing.entries.append(
                ListedEntry(
                    position: position,
                    name: safeName,
                    unpackedSize: declared > 0 ? UInt64(declared) : 0,
                    isDirectory: isDirectory,
                    isEncrypted: isEncrypted))
        }
    }

    private static func extractEntries(
        format: LibArchiveFormat, volumes: [URL], into staging: URL, keepBroken: Bool,
        namesInArchive: Set<String>, bridge: ExtractBridge, token: ExtractCancelToken
    ) -> LoopResult? {
        guard let a = archive_read_new() else { return .fatal("libarchive init failed") }
        defer { archive_read_free(a) }
        format.enableReader(a)

        // Only zip has decryptable entries; a 7z run never prompts.
        let passphrase = ZipPassphraseContext(broker: bridge.broker)
        if format == .zip {
            archive_read_set_passphrase_callback(
                a, Unmanaged.passUnretained(passphrase).toOpaque()
            ) { _, context in
                guard let context else { return nil }
                return Unmanaged<ZipPassphraseContext>.fromOpaque(context).takeUnretainedValue()
                    .passphrase()
            }
        }

        guard open(a, volumes: volumes) == ARCHIVE_OK else {
            return .fatal(format.notValidMessage)
        }
        // libarchive holds the passphrase context pointer (passUnretained) for the handle's
        // lifetime; pin it structurally rather than relying on incidental closure capture.
        return withExtendedLifetime(passphrase) {
            extractLoop(
                a: a, format: format, into: staging, keepBroken: keepBroken,
                namesInArchive: namesInArchive, bridge: bridge, token: token,
                passphrase: passphrase)
        }
    }

    private static func extractLoop(
        a: OpaquePointer, format: LibArchiveFormat, into staging: URL, keepBroken: Bool,
        namesInArchive: Set<String>, bridge: ExtractBridge, token: ExtractCancelToken,
        passphrase: ZipPassphraseContext
    ) -> LoopResult? {
        guard let disk = archive_write_disk_new() else { return .fatal("libarchive init failed") }
        defer { archive_write_free(disk) }
        // Entry names are sanitized and re-rooted onto an absolute staging path below, so
        // SECURE_NOABSOLUTEPATHS cannot be used (it would reject every write); the name-level
        // guards live in safeRelativePath. SECURE_SYMLINKS still refuses writing THROUGH a
        // symlink an earlier hostile entry planted — the classic zip-slip second stage.
        //
        // 7z leaves out ARCHIVE_EXTRACT_PERM: entries written on Windows carry no Unix mode,
        // libarchive gives them 0666/0777, and PERM would skip the umask and deliver
        // world-writable files. Without it the umask applies and execute bits still survive.
        var flags =
            ARCHIVE_EXTRACT_TIME | ARCHIVE_EXTRACT_SECURE_SYMLINKS
            | ARCHIVE_EXTRACT_SECURE_NODOTDOT
        if format == .zip { flags |= ARCHIVE_EXTRACT_PERM }
        archive_write_disk_set_options(disk, flags)
        archive_write_disk_set_standard_lookup(disk)
        // /var (and any symlinked user destination) must be fully resolved or
        // SECURE_SYMLINKS refuses every write. NOT resolvingSymlinksInPath(): Foundation
        // deliberately prefers the /var alias over /private/var — POSIX realpath() is the
        // only API that yields the symlink-free truth.
        let stagingRoot = realPath(of: staging)

        // An entry not written is passed over. In a solid 7z its data still has to be
        // decoded to reach the next entry; libarchive would do that inside the next read,
        // where Cancel cannot interrupt it, so 7z drains it here block by block instead.
        // A non-solid 7z is no cheaper: libarchive 3.7.4 jumps over a folder without
        // decoding it only while nothing has been read yet (its list-mode shortcut in
        // skip_stream); once one entry has been extracted, archive_read_data_skip decodes
        // every skipped byte too (measured: 0.10 s for 256 MiB of zeros after one read,
        // 0.000 s before any). Draining costs the same CPU, writes nothing, and can be
        // cancelled between blocks.
        func passOver() -> LoopResult? {
            format == .sevenZip ? drain(a, token: token, format: format) : nil
        }

        // Genuine data damage (CRC / lying size) — distinct from safety/permission SKIPS,
        // which are warnings that must not read as "the archive is damaged".
        var sawDataFailure = false
        // Byte-exact: names Swift compares as equal but that differ in Unicode form are not
        // duplicates; the file system decides below whether they collide.
        var seenNames = Set<[UInt8]>()
        var entryIndex = 0
        var entry: OpaquePointer?
        while true {
            if token.isCancelled { return .cancelled }
            let r = archive_read_next_header(a, &entry)
            if r == ARCHIVE_EOF { break }
            if r == ARCHIVE_FATAL { return failureResult(from: a, format: format) }
            guard r == ARCHIVE_OK || r == ARCHIVE_WARN, let entry else { continue }
            entryIndex += 1
            guard let rawName = entryName(entry) else {
                // Not dropped silently: the run reports a skip and reads as partial.
                bridge.skipUnnamed(position: entryIndex, reason: "not valid Unicode")
                if let stop = passOver() { return stop }
                continue
            }
            let isDirectory = entryIsDirectory(entry) || rawName.hasSuffix("/")
            guard !isRootEntry(rawName, isDirectory: isDirectory),
                let safeName = safeRelativePath(rawName)
            else {
                // Listed (and reported) already.
                if let stop = passOver() { return stop }
                continue
            }

            // A duplicate entry name (legal in zip and 7z, common in crafted archives) would
            // silently overwrite the first and double-count — skip the later twin.
            guard seenNames.insert(Array(safeName.utf8)).inserted else {
                bridge.skip(safeName, reason: "duplicate entry name", index: entryIndex)
                if let stop = passOver() { return stop }
                continue
            }

            // Refuse hostile symlink entries the way the RAR engine does (absolute target or
            // one that escapes the destination) — SECURE_SYMLINKS only blocks writing THROUGH
            // such a link, not creating it.
            if let unsafeTarget = unsafeSymlinkTarget(entry) {
                bridge.skip(
                    safeName, reason: "unsafe link → \(unsafeTarget)", index: entryIndex)
                if let stop = passOver() { return stop }
                continue
            }

            // Only files, folders and links are written. A FIFO would make whatever opens
            // it in the user's folder wait forever, and a device node is never wanted.
            if let kind = specialFileKind(entry) {
                bridge.skip(safeName, reason: "a \(kind), not a file", index: entryIndex)
                if let stop = passOver() { return stop }
                continue
            }

            // Names the Mac's file system treats as one (Readme.txt / README.txt, NFC / NFD
            // forms of café.txt) would land on each other: libarchive replaces a file in the
            // way, and removes one standing where a folder has to go. lstat decides what
            // counts as the same name, as the disk does. An earlier entry always keeps its
            // place: a later file is saved under a sibling name that no entry in the archive
            // uses (so a real entry never loses its own name to a renamed twin), and an entry
            // that needs a folder where a file already is gets skipped.
            var outputURL = stagingRoot.appendingPathComponent(safeName)
            if let blocker = fileInTheWay(of: safeName, under: stagingRoot) {
                bridge.skip(
                    safeName, reason: "\"\(blocker)\" is a file here, not a folder",
                    index: entryIndex)
                if let stop = passOver() { return stop }
                continue
            }
            switch occupancy(outputURL.path) {
            case .free:
                break
            case .directory where isDirectory:
                break  // The folder already exists (made for an earlier entry): merge.
            case .other where isDirectory:
                bridge.skip(
                    safeName, reason: "a file of the same name is already here",
                    index: entryIndex)
                if let stop = passOver() { return stop }
                continue
            case .directory, .other:
                let free = freeSibling(
                    of: outputURL, relativePath: safeName, avoiding: namesInArchive)
                bridge.note(
                    "Saved \"\(safeName)\" as \"\(free.lastPathComponent)\": an earlier entry already uses that name here (names that differ only in letter case or Unicode form are the same name on this disk)."
                )
                outputURL = free
            }
            archive_entry_set_pathname_utf8(entry, outputURL.path)

            if !isDirectory { bridge.fileStart(safeName, index: entryIndex) }

            let headerResult = archive_write_header(disk, entry)
            if headerResult < ARCHIVE_WARN {
                // FAILED/FATAL: the file was not created (a safety refusal, EEXIST, perms).
                // This is a SKIP, not data damage — don't taint the wrong-password heuristic
                // or the "archive damaged" verdict.
                let detail =
                    archive_error_string(disk).map { String(cString: $0) } ?? "unknown error"
                bridge.skip(safeName, reason: detail, index: entryIndex)
                if let stop = passOver() { return stop }
                continue
            }
            if headerResult == ARCHIVE_WARN {
                let detail =
                    archive_error_string(disk).map { String(cString: $0) } ?? ""
                if !detail.isEmpty { bridge.note("\(safeName): \(detail)") }
                // WARN = partial success: the file exists, data can still be pushed.
            }

            // Copy data for every non-directory entry whose size is unknown OR positive —
            // the streamable zip reader (used when the central directory is unreadable, the
            // damaged-tail case) leaves size UNSET, and gating on size>0 would write empty
            // files and report success. (Phase 5 review: silent data loss.)
            var failed: LoopResult?
            if !isDirectory
                && !(archive_entry_size_is_set(entry) != 0 && archive_entry_size(entry) == 0)
            {
                failed = copyData(
                    from: a, to: disk, format: format, declined: { passphrase.declined },
                    token: token, bridge: bridge)
            }
            archive_write_finish_entry(disk)

            if let failed {
                switch failed {
                case .cancelled, .passwordNeeded, .badPassword, .writeFailed:
                    return failed
                case .fatal, .unsupported:
                    // The archive cannot be read past this point. Files finished before it
                    // are still placed (see `stoppedWhileReading`); this one is cut short,
                    // so it fails like a damaged file and is kept only on request.
                    if !isDirectory {
                        bridge.fileDone(safeName, code: 12, index: entryIndex)
                        if !keepBroken { try? FileManager.default.removeItem(at: outputURL) }
                    }
                    return failed
                case .perFileFailures:
                    sawDataFailure = true
                    if !isDirectory {
                        bridge.fileDone(safeName, code: 12, index: entryIndex)
                        if !keepBroken { try? FileManager.default.removeItem(at: outputURL) }
                    }
                }
            } else if !isDirectory {
                bridge.fileDone(safeName, code: 0, index: entryIndex)
            }
        }
        return sawDataFailure ? .perFileFailures : nil
    }

    /// Streams one entry's data; nil on success.
    private static func copyData(
        from a: OpaquePointer, to disk: OpaquePointer, format: LibArchiveFormat,
        declined: () -> Bool, token: ExtractCancelToken, bridge: ExtractBridge
    ) -> LoopResult? {
        var buffer: UnsafeRawPointer?
        var size = 0
        var offset: Int64 = 0
        while true {
            if token.isCancelled { return .cancelled }
            let r = archive_read_data_block(a, &buffer, &size, &offset)
            if r == ARCHIVE_EOF { return nil }
            guard r == ARCHIVE_OK || r == ARCHIVE_WARN else {
                // The user declining the passphrase prompt surfaces here as a read error.
                if declined() { return .passwordNeeded }
                let message = archive_error_string(a).map { String(cString: $0) } ?? ""
                if format == .zip, message.localizedCaseInsensitiveContains("passphrase") {
                    return .badPassword
                }
                return r == ARCHIVE_FATAL
                    ? failureResult(from: a, format: format) : .perFileFailures
            }
            let w = archive_write_data_block(disk, buffer, size, offset)
            if w < ARCHIVE_WARN {
                // FAILED/FATAL is a real destination error. ARCHIVE_WARN ("Too much data:
                // truncating…", from an entry whose real data exceeds its declared size) is
                // per-file damage, not a disk failure — fall through and let the caller treat
                // the entry as a per-file failure rather than aborting the whole run.
                return .writeFailed("A write error occurred in the destination.")
            }
            if w == ARCHIVE_WARN { return .perFileFailures }
            bridge.addBytes(UInt64(size))
            // The 7z reader hands over an entry's last block with ARCHIVE_WARN when the
            // entry's CRC does not match ("7-Zip bad CRC"); the block is written first so
            // "Keep incorrectly expanded files" keeps every byte. (zip reports a bad CRC as
            // ARCHIVE_FAILED instead, handled above.)
            if format == .sevenZip, r == ARCHIVE_WARN { return .perFileFailures }
        }
    }

    /// Reads and discards the current entry's data, checking Cancel between blocks; nil when
    /// the entry ended (cleanly or with per-file damage nobody receives).
    private static func drain(
        _ a: OpaquePointer, token: ExtractCancelToken, format: LibArchiveFormat
    ) -> LoopResult? {
        var buffer: UnsafeRawPointer?
        var size = 0
        var offset: Int64 = 0
        while true {
            if token.isCancelled { return .cancelled }
            let r = archive_read_data_block(a, &buffer, &size, &offset)
            if r == ARCHIVE_EOF { return nil }
            if r == ARCHIVE_FATAL { return failureResult(from: a, format: format) }
            if r != ARCHIVE_OK && r != ARCHIVE_WARN { return nil }
        }
    }

    /// For a symlink entry, returns its target when that target is unsafe (absolute, or it
    /// escapes the entry's own directory via `..`); nil for safe links and non-links. Mirrors
    /// the CUnrar shim's unsafe-link policy so both extractors agree. (Phase 5 review)
    private static func unsafeSymlinkTarget(_ entry: OpaquePointer) -> String? {
        guard archive_entry_filetype(entry) == 0o120000,  // AE_IFLNK
            let raw = archive_entry_symlink(entry)
        else { return nil }
        let target = String(cString: raw)
        if target.hasPrefix("/") { return target }
        var depth = 0
        for part in target.split(separator: "/", omittingEmptySubsequences: true) {
            if part == ".." {
                depth -= 1
                if depth < 0 { return target }
            } else if part != "." {
                depth += 1
            }
        }
        return nil
    }

    /// What a FIFO, device or socket entry is, in words; nil for anything else.
    private static func specialFileKind(_ entry: OpaquePointer) -> String? {
        switch archive_entry_filetype(entry) {
        case 0o010000: return "named pipe"  // AE_IFIFO
        case 0o020000, 0o060000: return "device"  // AE_IFCHR, AE_IFBLK
        case 0o140000: return "socket"  // AE_IFSOCK
        default: return nil
        }
    }

    // MARK: - Helpers

    /// What already stands at a path in staging, by lstat: a link counts as "other".
    private enum Occupancy { case free, directory, other }

    private static func occupancy(_ path: String) -> Occupancy {
        var info = stat()
        guard lstat(path, &info) == 0 else { return .free }
        return (info.st_mode & S_IFMT) == S_IFDIR ? .directory : .other
    }

    /// The first parent folder of `relativePath` that already exists in staging as a file or
    /// link, as a relative path; nil when every parent is a folder or not made yet.
    private static func fileInTheWay(of relativePath: String, under root: URL) -> String? {
        let parents = relativePath.split(separator: "/").dropLast()
        var url = root
        for (depth, part) in parents.enumerated() {
            url.appendPathComponent(String(part))
            switch occupancy(url.path) {
            case .free: return nil
            case .directory: continue
            case .other: return parents.prefix(depth + 1).joined(separator: "/")
            }
        }
        return nil
    }

    /// How the disk compares two relative paths: letter case and Unicode form do not count
    /// (Swift's `String` equality already ignores the Unicode form). Folding a little more
    /// than a case-sensitive volume would only skips a few more numbers.
    private static func diskKey(_ relativePath: some StringProtocol) -> String {
        relativePath.folding(options: .caseInsensitive, locale: nil)
    }

    /// Every path an entry of the archive uses, its parent folders included (an entry
    /// `A 2.txt/inner.txt` claims `A 2.txt`), compared as `diskKey` compares them.
    private static func namesInArchive(_ entries: [ListedEntry]) -> Set<String> {
        var names = Set<String>()
        for entry in entries {
            var path = ""
            for part in entry.name.split(separator: "/") {
                path = path.isEmpty ? String(part) : path + "/" + part
                names.insert(diskKey(path))
            }
        }
        return names
    }

    /// "README 2.txt", "README 3.txt", … beside `url` (which is `relativePath` inside
    /// staging): the first name that nothing stands at and that no entry of the archive
    /// uses, so a later real entry still gets its own name.
    private static func freeSibling(
        of url: URL, relativePath: String, avoiding namesInArchive: Set<String>
    ) -> URL {
        let folder = url.deletingLastPathComponent()
        let parent = (relativePath as NSString).deletingLastPathComponent
        let name = url.lastPathComponent as NSString
        let ext = name.pathExtension
        let stem = name.deletingPathExtension
        var number = 2
        while true {
            let candidateName = ext.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(ext)"
            let candidatePath = parent.isEmpty ? candidateName : parent + "/" + candidateName
            let candidate = folder.appendingPathComponent(candidateName)
            if !namesInArchive.contains(diskKey(candidatePath)),
                occupancy(candidate.path) == .free
            {
                return candidate
            }
            number += 1
        }
    }

    /// AE_IFDIR is a casting macro in archive_entry.h and does not import into Swift.
    private static func entryIsDirectory(_ entry: OpaquePointer) -> Bool {
        archive_entry_filetype(entry) == 0o040000
    }

    /// Fully symlink-resolved path via POSIX realpath (Foundation's
    /// resolvingSymlinksInPath deliberately keeps the /var alias).
    private static func realPath(of url: URL) -> URL {
        guard let resolved = realpath(url.path, nil) else { return url }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    }

    private static func entryName(_ entry: OpaquePointer) -> String? {
        if let utf8 = archive_entry_pathname_utf8(entry) { return String(cString: utf8) }
        if let raw = archive_entry_pathname(entry) { return String(cString: raw) }
        return nil
    }

    /// A directory entry for the archive's own root (`./`, `/`, `.`), as bsdtar writes when
    /// given `.`: nothing to create and nothing hostile, so it is passed over without the
    /// "path escapes the destination" note.
    static func isRootEntry(_ raw: String, isDirectory: Bool) -> Bool {
        guard isDirectory else { return false }
        let normalized = raw.replacingOccurrences(of: "\\", with: "/")
        return normalized.split(separator: "/", omittingEmptySubsequences: true)
            .allSatisfy { $0 == "." }
    }

    /// Normalizes an entry path to a safe staging-relative path; nil = hostile (traversal /
    /// absolute / empty), and the entry is skipped.
    static func safeRelativePath(_ raw: String) -> String? {
        // Windows-built zips may use backslash separators.
        let normalized = raw.replacingOccurrences(of: "\\", with: "/")
        var components: [String] = []
        for part in normalized.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." { return nil }
            components.append(String(part))
        }
        // A top-level component using the staging prefix would be placed beside real output
        // and then reaped by a later run's stale-staging sweep — refuse it.
        if let first = components.first, first.hasPrefix(ExtractPlacement.stagingPrefix) {
            return nil
        }
        // An absolute path ("/tmp/x") loses its leading slash here, which re-roots it into
        // staging — but a SINGLE-component absolute name was clearly hostile intent too;
        // keeping the re-rooted form extracts the data safely either way.
        return components.isEmpty ? nil : components.joined(separator: "/")
    }

    private struct FailureText {
        var text: String
        var unsupported: Bool
    }

    /// libarchive's error for `a`, phrased for the log. 7z methods or encryption libarchive
    /// does not implement are called out as such, never as damage.
    private static func failureMessage(
        from a: OpaquePointer, format: LibArchiveFormat
    ) -> FailureText {
        let detail = archive_error_string(a).map { String(cString: $0) } ?? ""
        if format == .sevenZip {
            if detail.localizedCaseInsensitiveContains("encrypted") {
                return FailureText(text: sevenZipEncryptedMessage, unsupported: true)
            }
            let unsupportedMarkers = ["codec", "unsupported", "not supported", "unknown filter"]
            if unsupportedMarkers.contains(where: { detail.localizedCaseInsensitiveContains($0) }) {
                return FailureText(
                    text:
                        "This 7z archive uses a compression method ModernPAR cannot decode (\(detail)).",
                    unsupported: true)
            }
        }
        return FailureText(
            text: detail.isEmpty
                ? "The archive data is damaged." : "The archive is damaged: \(detail)",
            unsupported: false)
    }

    private static func failureResult(
        from a: OpaquePointer, format: LibArchiveFormat
    ) -> LoopResult {
        let failure = failureMessage(from: a, format: format)
        return failure.unsupported ? .unsupported(failure.text) : .fatal(failure.text)
    }
}

/// Holds the lazily-prompted passphrase for libarchive's callback, which requires a C string
/// that stays valid for the archive handle's lifetime. Single-threaded by contract: only the
/// engine-queue thread (via the libarchive callback) touches it.
final class ZipPassphraseContext: @unchecked Sendable {
    private let broker: PasswordBroker
    private var cString: UnsafeMutablePointer<CChar>?
    private(set) var declined = false

    init(broker: PasswordBroker) {
        self.broker = broker
    }

    func passphrase() -> UnsafePointer<CChar>? {
        if let cString { return UnsafePointer(cString) }
        if declined { return nil }
        guard let password = broker.passwordSync() else {
            declined = true
            return nil
        }
        cString = strdup(password)
        return cString.map { UnsafePointer($0) }
    }

    deinit {
        if let cString {
            cleandata(cString, strlen(cString))
            free(cString)
        }
    }
}

/// Best-effort scrub of a password buffer before freeing it.
private func cleandata(_ pointer: UnsafeMutablePointer<CChar>, _ count: Int) {
    memset_s(pointer, count, 0, count)
}
