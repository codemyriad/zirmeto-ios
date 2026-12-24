import Foundation
import ZirmetoEngine

extension LibraryScreenModel {
    /// Sends where the Library leads to the router, and a refused Transcribe to the error presenter.
    func connect(router: Router, recording: RecordingStore, errors: ErrorPresenter) {
        onEffect = { [weak router, weak recording, weak errors] effect in
            switch effect {
            case .openNote(let route): router?.show(route)
            case .openRecording: recording?.returnToRecording()
            case .openSettings: router?.show(.settings)
            case .openModelDownload(let noteID): router?.show(.modelDownload(noteID: noteID))
            case .refused(let refusal): errors?.present(refusal.message)
            }
        }
    }
}
