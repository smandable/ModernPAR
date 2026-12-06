import Testing

@testable import ModernPARCore

/// The PAR1 create controls say "recovery files", as the PAR2 form does, not "Pnn".
@MainActor
struct Par1CreateWordingTests {
    @Test func aFixedCountOutOfRangeNamesRecoveryFiles() {
        let model = CreateModel(kind: .par1)
        model.par1VolumeMode = .fixed
        model.par1FixedVolumeCount = 120
        #expect(
            model.validationErrors.contains(
                "The number of recovery files must be a number between 0 and 99."))
        #expect(!model.validationErrors.joined().contains("Pnn"))
    }

    @Test func aFilesPerRecoveryFileOutOfRangeSaysSo() {
        let model = CreateModel(kind: .par1)
        model.par1VolumeMode = .byFileCount
        model.par1FilesPerVolume = 0
        #expect(
            model.validationErrors.contains(
                "Files per recovery file must be a number between 1 and 99."))
    }
}
