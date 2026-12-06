import Foundation
import Testing

@testable import ModernPARCore

/// The create window shows no red "add a file" line before anything has been done: the empty
/// list already says to add files. Once files are listed, every error shows.
@MainActor
struct CreateFormMessagesTests {
    @Test func anEmptyListShowsNoErrors() {
        for kind in [ParKind.par2, .par1] {
            let model = CreateModel(kind: kind)
            #expect(!model.validationErrors.isEmpty, "an empty set cannot be created")
            #expect(model.shownValidationErrors.isEmpty)
            #expect(!model.canCreate)
        }
    }

    @Test func aListOfOnlyEmptyFilesSaysWhy() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("createform-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let empty = dir.appendingPathComponent("empty.txt")
        try Data().write(to: empty)
        let model = CreateModel(kind: .par2)
        model.add([empty])
        #expect(model.shownValidationErrors == ["Add at least one non-empty file to protect."])
    }
}
