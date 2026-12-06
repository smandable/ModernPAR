import ModernPARCore

/// What an empty file list says when the window does have something open: the item's name
/// and where its run stands. A run can end before any file is listed (an archive that fails
/// in its list pass, a set that cannot be read), and "No PAR set open" there contradicts the
/// window's own title and status line.
struct EmptyListPlaceholder: Equatable {
    let title: String
    let systemImage: String
    let message: String

    /// Nil when the window has nothing open (the list keeps its "No PAR set open" prompt) or
    /// the list has rows.
    static func make(
        openedName: String?, rowCount: Int, kind: FileListKind, docStatus: DocStatus,
        isBusy: Bool
    ) -> EmptyListPlaceholder? {
        guard let openedName, !openedName.isEmpty, rowCount == 0 else { return nil }
        let isArchive = kind == .archive
        let image = isArchive ? "archivebox" : "doc"
        if isBusy {
            return EmptyListPlaceholder(
                title: openedName, systemImage: image,
                message: isArchive ? "Reading the archive…" : "Reading the file list…")
        }
        if docStatus.isFailureEndState {
            return EmptyListPlaceholder(
                title: openedName, systemImage: "exclamationmark.triangle",
                message: isArchive
                    ? "Failed before any file was listed. Nothing was extracted."
                    : "Failed before any file was listed.")
        }
        if docStatus == .cancelled {
            return EmptyListPlaceholder(
                title: openedName, systemImage: image,
                message: "Canceled before any file was listed.")
        }
        return EmptyListPlaceholder(
            title: openedName, systemImage: image,
            message: isArchive ? "Not extracted yet." : "No files listed.")
    }
}
