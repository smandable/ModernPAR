import Foundation
import Par2Kit
import Testing

@testable import ModernPARCore

/// How a `.7z` reaches the 7z extractor (v1.3): file-type detection, the app model's routing
/// for opens, drops, ⌘U and post-processing, the Finder service grouping, and the standard
/// 7z rules — including the one-time addition to rules saved by earlier versions.
@MainActor
struct SevenZipRoutingTests {

    struct TaggedExtractor: ArchiveExtractor {
        let tag: String
        func extract(
            _ archive: SessionRoute, options: ExtractOptions, password: any PasswordProvider,
            conflicts: any ConflictResolver
        ) -> AsyncStream<EngineEvent> {
            AsyncStream { $0.finish() }
        }
    }

    private func tempFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("7z-routing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func write(_ bytes: [UInt8], to url: URL) throws {
        try Data(bytes + Array(repeating: 0, count: 64)).write(to: url)
    }

    private static let sevenZipMagic: [UInt8] = [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]
    private static let rarMagic: [UInt8] = [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00]

    // MARK: - File types

    @Test func sevenZipNamesAndSniffedSplitsAreArchives() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(ArchiveFileTypes.is7zArchive(URL(fileURLWithPath: "/x/Movie.7z")))
        #expect(ArchiveFileTypes.is7zArchive(URL(fileURLWithPath: "/x/MOVIE.7Z")))
        // Every volume of a named split routes to 7z (the extractor starts from .001).
        #expect(ArchiveFileTypes.is7zArchive(URL(fileURLWithPath: "/x/Movie.7z.001")))
        #expect(ArchiveFileTypes.is7zArchive(URL(fileURLWithPath: "/x/Movie.7z.014")))
        #expect(!ArchiveFileTypes.is7zArchive(URL(fileURLWithPath: "/x/Movie.7zip")))
        #expect(!ArchiveFileTypes.is7zArchive(URL(fileURLWithPath: "/x/Movie.zip")))

        // A bare name.001 is 7z only when its bytes say so; a RAR one stays RAR.
        let sevenZipSplit = folder.appendingPathComponent("data.001")
        try write(Self.sevenZipMagic, to: sevenZipSplit)
        let rarSplit = folder.appendingPathComponent("other.001")
        try write(Self.rarMagic, to: rarSplit)
        let junkSplit = folder.appendingPathComponent("junk.001")
        try write([0x00, 0x01, 0x02, 0x03, 0x04, 0x05], to: junkSplit)
        #expect(ArchiveFileTypes.is7zArchive(sevenZipSplit))
        #expect(!ArchiveFileTypes.isRARArchive(sevenZipSplit))
        #expect(!ArchiveFileTypes.is7zArchive(rarSplit))
        #expect(ArchiveFileTypes.isRARArchive(rarSplit))
        #expect(!ArchiveFileTypes.isArchive(junkSplit))
        #expect(ArchiveFileTypes.isArchive(sevenZipSplit))
        #expect(ArchiveFileTypes.isArchive(URL(fileURLWithPath: "/x/Movie.7z")))
    }

    /// A folder scan sniffs every name.001. A FIFO with that name must never be opened or
    /// read: with no writer the open waits forever, and with one the reads take whatever it
    /// sends. Here each FIFO is held open by the test with the signature already queued, so
    /// sniffing it would succeed (and not hang) — it has to say "not an archive" unread.
    @Test func sniffingNeverOpensAFIFO() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let sevenZipFIFO = folder.appendingPathComponent("s.001")
        let rarFIFO = folder.appendingPathComponent("r.001")
        var holders: [(fd: Int32, queued: Int)] = []
        defer { for holder in holders { close(holder.fd) } }
        for (url, magic) in [(sevenZipFIFO, Self.sevenZipMagic), (rarFIFO, Self.rarMagic)] {
            #expect(mkfifo(url.path, 0o600) == 0)
            let fd = open(url.path, O_RDWR | O_NONBLOCK)
            try #require(fd >= 0)
            holders.append((fd, magic.count))
            #expect(
                magic.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) } == magic.count)
        }
        #expect(!ArchiveFileTypes.is7zArchive(sevenZipFIFO))
        #expect(!ArchiveFileTypes.isRARArchive(rarFIFO))
        #expect(!ArchiveFileTypes.isArchive(sevenZipFIFO))

        // Nothing was read: the queued signatures are still there.
        for holder in holders {
            var buffer = [UInt8](repeating: 0, count: 16)
            #expect(read(holder.fd, &buffer, buffer.count) == holder.queued)
        }

        // A link to a real split is still followed, and a folder is not an archive.
        let real = folder.appendingPathComponent("real.001")
        try write(Self.sevenZipMagic, to: real)
        let link = folder.appendingPathComponent("link.001")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(ArchiveFileTypes.is7zArchive(link))
        let directory = folder.appendingPathComponent("dir.001")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        #expect(!ArchiveFileTypes.isArchive(directory))
    }

    // MARK: - App model routing (open, drop, ⌘U, post-processing)

    private func model() -> AppModel {
        AppModel(
            par2Engine: MockEngine(),
            archiveExtractor: TaggedExtractor(tag: "rar"),
            zipExtractor: TaggedExtractor(tag: "zip"),
            sevenZipExtractor: TaggedExtractor(tag: "7z"))
    }

    private func tag(_ extractor: (any ArchiveExtractor)?) -> String? {
        (extractor as? TaggedExtractor)?.tag
    }

    @Test func archivesRouteToTheirOwnExtractor() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = model()
        let sniffed = folder.appendingPathComponent("data.001")
        try write(Self.sevenZipMagic, to: sniffed)
        #expect(tag(model.extractor(forArchiveAt: URL(fileURLWithPath: "/x/a.7z"))) == "7z")
        #expect(tag(model.extractor(forArchiveAt: URL(fileURLWithPath: "/x/a.7z.002"))) == "7z")
        #expect(tag(model.extractor(forArchiveAt: sniffed)) == "7z")
        #expect(tag(model.extractor(forArchiveAt: URL(fileURLWithPath: "/x/a.zip"))) == "zip")
        #expect(tag(model.extractor(forArchiveAt: URL(fileURLWithPath: "/x/a.rar"))) == "rar")
        #expect(tag(model.extractor(for: .builtIn7z)) == "7z")
        #expect(tag(model.extractor(for: .builtInUnzip)) == "zip")
    }

    @Test func openingASevenZipMakesAnExtractionRoute() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let archive = folder.appendingPathComponent("a.7z")
        try write(Self.sevenZipMagic, to: archive)
        let route = model().makeRoute(opening: archive)
        #expect(route.mode == .extractArchive)
        #expect(route.anchorBookmark != nil)
    }

    // MARK: - Finder service

    @Test func finderServiceCollapsesSplitVolumesAndKeepsSingleArchives() {
        let folder = URL(fileURLWithPath: "/Volumes/Data/Downloads", isDirectory: true)
        let urls = [
            folder.appendingPathComponent("Movie.7z.003"),
            folder.appendingPathComponent("Movie.7z.001"),
            folder.appendingPathComponent("Movie.7z.002"),
            folder.appendingPathComponent("Photos.7z"),
            folder.appendingPathComponent("notes.txt"),
        ]
        let result = FinderServiceRouting.verifyTargets(from: urls, isDirectory: { _ in false })
        let names = (try? result.get())?.map(\.lastPathComponent)
        #expect(names == ["Movie.7z.001", "Photos.7z"])
        #expect(
            FinderServiceRouting.Rejection.nothingToVerify.message.contains("7z"))
    }

    // MARK: - Post-processing rules

    @Test func standardRulesExtractZipThenSevenZipBeforeThePinnedUnrar() {
        let rules = PostProcessRules.standard
        #expect(rules.rules.map(\.action) == [.builtInUnzip, .builtIn7z, .builtIn7z])
        #expect(rules.allRules.last?.id == PostProcessRules.builtInUnrarID)

        let single = rules.firstMatch(in: ["readme.nfo", "Movie.7z"])
        #expect(single?.rule.action == .builtIn7z)
        #expect(single?.filename == "Movie.7z")

        // A split matches on its first volume, whatever order the roster lists them in.
        let split = rules.firstMatch(in: ["Movie.7z.002", "Movie.7z.001", "Movie.7z.003"])
        #expect(split?.rule.action == .builtIn7z)
        #expect(split?.filename == "Movie.7z.001")
        #expect(rules.firstMatch(in: ["Movie.7z.002"]) == nil)
    }

    @Test func sevenZipRulesAreAddedOnceToOlderSavedRules() {
        let custom = PostProcessRule(name: "Comics", pattern: "*.cbr", action: .builtInUnrar)
        let unzip = PostProcessRules.standard.rules[0]
        let older = PostProcessRules(rules: [custom, unzip])
        let updated = older.addingStandard7zRules()
        #expect(
            updated.rules.map(\.id) == [
                custom.id, unzip.id, PostProcessRules.standard7zID,
                PostProcessRules.standard7zSplitID,
            ])
        #expect(updated.addingStandard7zRules() == updated)

        // Without the Unzip rule they still go last among the user rules.
        let noUnzip = PostProcessRules(rules: [custom]).addingStandard7zRules()
        #expect(noUnzip.rules.map(\.action) == [.builtInUnrar, .builtIn7z, .builtIn7z])
        #expect(noUnzip.allRules.last?.id == PostProcessRules.builtInUnrarID)
    }

    /// The editor appends new rules after Built-in Unzip, so that is where a 7z rule written
    /// before v1.3 sits. It must keep matching first.
    @Test func aUserSevenZipRuleAfterUnzipKeepsWinning() {
        let unzip = PostProcessRules.standard.rules[0]
        let keka = PostProcessRule(
            name: "Keka", pattern: "*.7z",
            action: .openWithApp(appPath: "/Applications/Keka.app", appName: "Keka"))
        let updated = PostProcessRules(rules: [unzip, keka]).addingStandard7zRules()
        // The single-file rule is already claimed; only the split rule is new, and it is last.
        #expect(updated.rules.map(\.id) == [unzip.id, keka.id, PostProcessRules.standard7zSplitID])
        #expect(updated.firstMatch(in: ["Movie.7z"])?.rule.id == keka.id)
        #expect(updated.firstMatch(in: ["Movie.7z.001"])?.rule.action == .builtIn7z)
    }

    @Test(arguments: ["*.001", "*.7z.001"])
    func aUserSplitRuleKeepsWinning(pattern: String) {
        let unzip = PostProcessRules.standard.rules[0]
        let mine = PostProcessRule(name: "Splits", pattern: pattern, action: .openInFinder)
        let updated = PostProcessRules(rules: [unzip, mine]).addingStandard7zRules()
        #expect(updated.rules.map(\.id) == [unzip.id, mine.id, PostProcessRules.standard7zID])
        #expect(updated.firstMatch(in: ["Movie.7z.001"])?.rule.id == mine.id)
        #expect(updated.firstMatch(in: ["Movie.7z"])?.rule.id == PostProcessRules.standard7zID)
    }

    @Test func aRuleThatMatchesOnlySomeSevenZipNamesStillGetsTheStandardRulesAfterIt() {
        let mine = PostProcessRule(name: "Shows", pattern: "Show*.7z", action: .openInFinder)
        let updated = PostProcessRules(rules: [mine]).addingStandard7zRules()
        #expect(
            updated.rules.map(\.id) == [
                mine.id, PostProcessRules.standard7zID, PostProcessRules.standard7zSplitID,
            ])
        #expect(updated.firstMatch(in: ["Show.S01.7z"])?.rule.id == mine.id)
        #expect(updated.firstMatch(in: ["Movie.7z"])?.rule.id == PostProcessRules.standard7zID)
    }

    @Test func settingsAddTheSevenZipRulesOnceAndKeepADeletion() throws {
        let name = "7z-rules-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        // Rules saved by an earlier version: just the Unzip rule.
        let older = PostProcessRules(rules: [PostProcessRules.standard.rules[0]])
        defaults.set(try JSONEncoder().encode(older), forKey: Settings.Keys.rules)

        let first = Settings(defaults: defaults)
        #expect(first.postProcessRules == PostProcessRules.standard)

        // The user deletes the 7z rules; the next launch must not bring them back.
        first.postProcessRules.delete(PostProcessRules.standard7zID)
        first.postProcessRules.delete(PostProcessRules.standard7zSplitID)
        let second = Settings(defaults: defaults)
        #expect(second.postProcessRules == older)
    }

    @Test func settingsKeepAUserSevenZipRuleFirst() throws {
        let name = "7z-rules-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let mine = PostProcessRule(name: "Mine", pattern: "*.7z", action: .openInFinder)
        let older = PostProcessRules(rules: [PostProcessRules.standard.rules[0], mine])
        defaults.set(try JSONEncoder().encode(older), forKey: Settings.Keys.rules)
        let loaded = Settings(defaults: defaults).postProcessRules
        #expect(loaded.firstMatch(in: ["Movie.7z"])?.rule.id == mine.id)
        #expect(loaded.rules.last?.id == PostProcessRules.standard7zSplitID)
    }

    @Test func freshSettingsUseTheStandardRules() throws {
        let name = "7z-rules-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        #expect(Settings(defaults: defaults).postProcessRules == PostProcessRules.standard)
        #expect(defaults.bool(forKey: Settings.Keys.rules7zAdded))
    }
}
