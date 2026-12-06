import Testing

@testable import ModernPARUI

/// The menus use today's words: "PAR2" and "PAR1", "Open…" for everything that opens, and
/// names that say what an item does rather than MacPAR deLuxe's.
struct MenuTitlesTests {
    @Test func theFileMenuNamesTheFormatsAsOneWord() {
        #expect(MenuTitles.newPar2Set == "New PAR2 Set")
        #expect(MenuTitles.newPar1Set == "New PAR1 Set")
        #expect(MenuTitles.open == "Open…")
        #expect(MenuTitles.extractArchive == "Extract Archive…")
    }

    @Test func theOperationMenuSaysWhatEachItemDoes() {
        #expect(MenuTitles.verifyAndRepair == "Verify and Repair")
        #expect(MenuTitles.verifyOnly == "Verify Only")
        #expect(MenuTitles.createSet == "Create Set")
        #expect(MenuTitles.cancelOperation == "Cancel Operation")
        #expect(MenuTitles.runPostProcessing == "Run Post-Processing")
    }

    @Test func theEditMenuSelectsFilesWithProblems() {
        #expect(MenuTitles.selectFilesWithProblems == "Select Files with Problems")
    }
}
