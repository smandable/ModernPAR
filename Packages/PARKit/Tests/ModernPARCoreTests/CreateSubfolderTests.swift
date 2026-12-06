import Foundation
import Testing

@testable import ModernPARCore

/// The New PAR 2 Set window takes folder trees (v1.3): one common root, paths relative to it.
@MainActor
struct CreateSubfolderTests {
    private func makeTree(_ files: [String: Int], folders: [String] = []) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("subfolders-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for folder in folders {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        for (path, size) in files {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 7, count: size).write(to: url)
        }
        return root
    }

    @Test func aDroppedTreeIsAddedWithRelativePaths() throws {
        let root = try makeTree([
            "top.bin": 10, "Disc 1/Träck 01.flac": 20, "a b/c d/e é.txt": 30,
            "Disc 1/empty.bin": 0,
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let model = CreateModel()
        model.add([root])

        #expect(
            model.items.map(\.name) == [
                "a b/c d/e é.txt", "Disc 1/empty.bin", "Disc 1/Träck 01.flac", "top.bin",
            ])
        #expect(model.root?.lastPathComponent == root.lastPathComponent)
        #expect(model.defaultParName == root.lastPathComponent)
        #expect(model.skippedEmptyItems.map(\.name) == ["Disc 1/empty.bin"])
        #expect(model.includedItemCount == 3)
        // The preview counts the names the set stores: the relative paths.
        #expect(
            model.layoutSourceFiles.map(\.nameByteCount).sorted()
                == model.items.filter { !$0.isEmpty }.map(\.relativePath.utf8.count).sorted())
        #expect(model.canCreate)
    }

    @Test func accentedFolderAndFileNamesStayUnderTheRoot() throws {
        let root = try makeTree([:])
        defer { try? FileManager.default.removeItem(at: root) }
        // Written through POSIX, so the disk holds the precomposed (NFC) bytes.
        try #require(mkdir(root.path + "/caf\u{E9}", 0o755) == 0)
        let path = root.path + "/caf\u{E9}/r\u{E9}sum\u{E9}.txt"
        let descriptor = open(path, O_CREAT | O_WRONLY, 0o644)
        try #require(descriptor >= 0)
        _ = write(descriptor, "x", 1)
        close(descriptor)

        let model = CreateModel()
        model.add([root])
        let name = try #require(model.items.first?.relativePath)
        // Recorded in the spelling every path reaches the engine in (URL paths decompose).
        #expect(
            Array(name.utf8)
                == Array("caf\u{E9}/r\u{E9}sum\u{E9}.txt".decomposedStringWithCanonicalMapping.utf8)
        )
        let parFile = try #require(model.root).appendingPathComponent("set.par2")
        let request = model.makeRequest(parFile: parFile, folderBookmark: nil)
        #expect(
            request.files.first?.path.hasPrefix(parFile.deletingLastPathComponent().path + "/")
                == true)
    }

    @Test func everyRequestPathStartsWithTheRootSpelling() throws {
        let root = try makeTree(["x/y/z.bin": 5, "w.bin": 5])
        defer { try? FileManager.default.removeItem(at: root) }
        let model = CreateModel()
        model.add([root])
        let parFile = try #require(model.root).appendingPathComponent("set.par2")
        let request = model.makeRequest(parFile: parFile, folderBookmark: nil)
        let prefix = parFile.deletingLastPathComponent().path + "/"
        #expect(request.files.allSatisfy { $0.path.hasPrefix(prefix) })
        #expect(request.files.count == 2)
    }

    @Test func aParFileNamedThroughAnotherSpellingOfTheRootGetsThatSpelling() throws {
        // The temporary folder is reached through /var, a link to /private/var: the items
        // hold the resolved paths, the .par2 here is named through the link.
        let root = try makeTree(["x/y.bin": 5, "w.bin": 5])
        defer { try? FileManager.default.removeItem(at: root) }
        let model = CreateModel()
        model.add([root])
        let parFile = root.appendingPathComponent("set.par2")
        try #require(parFile.deletingLastPathComponent().path != model.root?.path)
        let request = model.makeRequest(parFile: parFile, folderBookmark: nil)
        #expect(
            request.files.map(\.path).sorted() == [root.path + "/w.bin", root.path + "/x/y.bin"])

        // A .par2 somewhere else keeps the items as they are (and the engine refuses it).
        let elsewhere = FileManager.default.temporaryDirectory.appendingPathComponent("set.par2")
        #expect(
            model.makeRequest(parFile: elsewhere, folderBookmark: nil).files
                == model.items.map(\.url))
    }

    @Test func hiddenEntriesAndLinksAreLeftOutAndPackagesAreKept() throws {
        let root = try makeTree([
            "keep.bin": 4, ".DS_Store": 4, ".hidden/inside.bin": 4, "Tool.app/Contents/bin": 4,
        ])
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = try makeTree(["far.bin": 4])
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("loop"), withDestinationURL: root)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("away"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("file-link"),
            withDestinationURL: outside.appendingPathComponent("far.bin"))

        let model = CreateModel()
        model.add([root])
        #expect(model.items.map(\.name) == ["keep.bin", "Tool.app/Contents/bin"])
        #expect(model.lastRejection?.contains("3 symbolic links") == true)
    }

    @Test func emptyFoldersAddNothingAndSaySo() throws {
        let root = try makeTree([:], folders: ["a/b", "c"])
        defer { try? FileManager.default.removeItem(at: root) }
        let model = CreateModel()
        model.add([root])
        #expect(model.items.isEmpty)
        #expect(model.lastRejection?.contains("holds no files") == true)
    }

    @Test func anUnreadableFolderIsNamed() throws {
        let root = try makeTree(["ok.bin": 4, "locked/secret.bin": 4])
        let locked = root.appendingPathComponent("locked")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: root)
        }
        let model = CreateModel()
        model.add([root])
        #expect(model.items.map(\.name) == ["ok.bin"])
        #expect(model.lastRejection?.contains("“locked”") == true)
    }

    @Test func aTreeOverTheFileCeilingIsRefusedWhole() throws {
        let root = try makeTree([:], folders: ["a", "b"])
        defer { try? FileManager.default.removeItem(at: root) }
        let count = CreateOptions.maxSourceBlocks + 1
        for index in 0..<count {
            let folder = index % 2 == 0 ? "a" : "b"
            FileManager.default.createFile(
                atPath: root.appendingPathComponent("\(folder)/f\(index)").path, contents: nil)
        }
        let model = CreateModel()
        model.add([root])
        #expect(model.items.isEmpty)
        #expect(model.lastRejection?.contains("more than 32,768 files") == true)
    }

    @Test func aTreeOverTheEntryLimitSaysSoNotThatItHasTooManyFiles() throws {
        // Ten files and a dozen empty folders: far under the file ceiling, over a limit of 15.
        let root = try makeTree(
            Dictionary(uniqueKeysWithValues: (0..<10).map { ("f\($0)", 1) }),
            folders: (0..<12).map { "d\($0)" })
        defer { try? FileManager.default.removeItem(at: root) }
        let collected = CreateModel.collect([root], kind: .par2, maxEntries: 15)
        let refusal = try #require(collected.groups.first?.refusal)
        #expect(refusal.contains("more than 15 items"))
        #expect(!refusal.contains("files —"))
        #expect(collected.groups.first?.files.isEmpty == true)
    }

    @Test func filesFromSiblingFoldersShareTheirParentAsRoot() throws {
        let root = try makeTree(["A/one.bin": 4, "B/two.bin": 4, "loose.bin": 4])
        defer { try? FileManager.default.removeItem(at: root) }
        let model = CreateModel()
        model.add([root.appendingPathComponent("A")])
        #expect(model.items.map(\.name) == ["one.bin"])
        model.add([root.appendingPathComponent("loose.bin")])
        #expect(model.items.map(\.name) == ["A/one.bin", "loose.bin"])
        model.add([root.appendingPathComponent("B/two.bin")])
        #expect(model.items.map(\.name) == ["A/one.bin", "B/two.bin", "loose.bin"])

        // Taking files out narrows the root again.
        model.remove(Set(model.items.filter { !$0.name.hasPrefix("A/") }.map(\.id)))
        #expect(model.items.map(\.name) == ["one.bin"])
        #expect(model.root?.lastPathComponent == "A")
    }

    @Test func filesWithNoUsableCommonFolderAreRefused() throws {
        // /tmp and the per-user temporary folder share only /private.
        let tmp = URL(fileURLWithPath: "/tmp").appendingPathComponent(
            "subfolders-\(UUID().uuidString).bin")
        try Data([1]).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let root = try makeTree(["here.bin": 4])
        defer { try? FileManager.default.removeItem(at: root) }
        let model = CreateModel()
        model.add([root.appendingPathComponent("here.bin")])
        let added = model.add([tmp])
        #expect(added.isEmpty)
        #expect(model.lastRejection?.contains("one common folder") == true)
    }

    @Test func aPAR1WindowGivenATreeSaysItHasNoFolders() throws {
        let root = try makeTree(["top.bin": 4, "sub/deep.bin": 4])
        defer { try? FileManager.default.removeItem(at: root) }
        let model = CreateModel(kind: .par1)
        model.add([root])
        #expect(model.items.map(\.name) == ["top.bin"])
        #expect(model.lastRejection?.contains("a PAR1 set has no folders") == true)
    }

    @Test func addingManyPickedFilesIsLinearWork() throws {
        // Each picked file is a group of its own (a Finder selection, the Add panel).
        let root = try makeTree([:], folders: ["a", "b", "c"])
        defer { try? FileManager.default.removeItem(at: root) }
        let count = 3_000
        var picked: [URL] = []
        for index in 0..<count {
            let url = root.appendingPathComponent(["a", "b", "c"][index % 3] + "/f\(index)")
            FileManager.default.createFile(atPath: url.path, contents: Data([1]))
            picked.append(url)
        }
        let model = CreateModel()
        model.add(picked)
        #expect(model.items.count == count)
        #expect(model.root?.lastPathComponent == root.lastPathComponent)
        // One root check per folder first seen, not per file; anchors hashed once per file
        // (the old per-group rebuild hashed about count² / 2 = 4.5 million).
        #expect(model.rootChecks == 3)
        #expect(model.anchorsHashed <= count)

        // A second add starts from what is there: still linear in the list.
        let more = root.appendingPathComponent("a/late")
        FileManager.default.createFile(atPath: more.path, contents: Data([1]))
        let before = model.anchorsHashed
        model.add([more])
        #expect(model.anchorsHashed - before <= count + 2)
        #expect(model.rootChecks == 3)
    }

    /// The files already in the list no longer share a usable folder now — a disk went away
    /// or changed since they were added. A new folder is still checked against their common
    /// folder, not against itself alone.
    @Test func aFolderAddedWhenTheListsRootNoLongerChecksIsStillHeldToIt() throws {
        let tree = try makeTree(["a/one.bin": 4, "b/two.bin": 4])
        defer { try? FileManager.default.removeItem(at: tree) }
        let elsewhere = URL(fileURLWithPath: "/tmp").appendingPathComponent(
            "subfolders-\(UUID().uuidString).bin")
        try Data([1]).write(to: elsewhere)
        defer { try? FileManager.default.removeItem(at: elsewhere) }
        let model = CreateModel()
        model.add([tree.appendingPathComponent("a"), tree.appendingPathComponent("b")])
        #expect(model.items.count == 2)

        // Every path now reports a disk of its own, so the list's own root no longer checks.
        model.volumeOf = { $0 as NSString }
        #expect(
            CreateModel.validRoot(for: Set(model.items.map(\.anchor)), volume: model.volumeOf)
                == nil)

        let added = model.add([elsewhere])
        #expect(added.isEmpty)
        #expect(model.items.count == 2)
        #expect(model.lastRejection?.contains("one common folder") == true)
    }

    /// A folder whose name starts with a combining mark is still a folder of its own.
    @Test func theCommonFolderSplitsAtEverySlash() {
        #expect(CreateModel.commonFolder(of: ["/v/w/d/\u{301}a", "/v/w/d/\u{301}b"]) == "/v/w/d")
        #expect(
            CreateModel.validRoot(for: ["/v/\u{301}a/x", "/v/\u{301}b/y"], volume: { _ in nil })
                == nil)
    }

    @Test func backgroundAddsLandInTheOrderAsked() async throws {
        // A PAR1 window takes files from one folder: whichever add lands first wins. The first
        // add is a big folder (a slow walk), the second a single file elsewhere (a fast one).
        let big = try makeTree(
            Dictionary(uniqueKeysWithValues: (0..<2_000).map { ("f\($0)", 1) }))
        defer { try? FileManager.default.removeItem(at: big) }
        let small = try makeTree(["only.bin": 1])
        defer { try? FileManager.default.removeItem(at: small) }
        let model = CreateModel(kind: .par1)
        let first = Task { await model.addInBackground([big]) }
        let second = Task {
            await model.addInBackground([small.appendingPathComponent("only.bin")])
        }
        let firstAdded = await first.value
        let secondAdded = await second.value
        #expect(firstAdded.count == 2_000)
        #expect(secondAdded.isEmpty)
        #expect(model.lastRejection?.contains("“only.bin” is in a different folder") == true)
        #expect(!model.isCollecting)
    }

    @Test func backgroundAddMatchesTheDirectOne() async throws {
        let root = try makeTree(["x/1.bin": 4, "2.bin": 4])
        defer { try? FileManager.default.removeItem(at: root) }
        let model = CreateModel()
        let added = await model.addInBackground([root])
        #expect(added == ["2.bin", "x/1.bin"])
        #expect(!model.isCollecting)
    }
}
