import SwiftUI
import ZirmetoEngine
import ZirmetoNotebook

/// Rename, from the Library and from the note screen alike (Android uses one Rename dialog for both): `RenameSheet`
/// with the 200-character limit and "Enter a title."; Save stores the trimmed title (`LibraryScreenModel.rename`),
/// and a title Zirmeto made can be saved as it is, which makes it the person's.
struct RenameNoteDialog: View {
    let noteID: UUID
    var draft: String?
    var titleChanged: (String) -> Void = { _ in }
    @Environment(LibraryStore.self) private var library
    @Environment(LibraryScreenModel.self) private var model
    @Environment(RecordingStore.self) private var recording

    var body: some View {
        let note = library.note(noteID)
        RenameSheet(navigationTitle: LibraryCopy.rename, fieldLabel: LibraryCopy.titleLabel,
                    original: note?.title ?? "", savesUnchanged: note.map { $0.titleSource != .user } ?? false,
                    draft: draft, limit: NoteTitles.maxLength,
                    blankMessage: LibraryCopy.titleBlank, saveLabel: LibraryCopy.save, cancelLabel: LibraryCopy.cancel,
                    clean: NoteTitles.clean, textChanged: titleChanged) { title in
            let saved = model.rename(noteID, to: title)
            if saved {
                if recording.state.activeRecording?.noteID == noteID {
                    recording.controller.setTitle(title)
                } else if recording.state == .finishing(noteID: noteID) {
                    recording.controller.preserveFinishingRename(title, for: noteID)
                }
            }
            return saved
        }
    }
}
