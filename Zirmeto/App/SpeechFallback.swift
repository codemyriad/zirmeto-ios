import Foundation
import ZirmetoEngine
import ZirmetoNotebook

/// Which recognizer takes over a job whose own recognizer is retired or unavailable
/// (`TranscriptionCoordinator.Parts.fallbackRecognizer`): Whistle is retired (D-1662 / D-1665), so any stored
/// Whistle job re-routes to the device's selected recognizer when available.
enum SpeechFallback {
    static func recognizer(for job: Job, transcriber: any Transcribing) async -> String? {
        guard job.recognizer == SpeechRecognizer.whistle.rawValue,
              transcriber.recognizer != .whistle,
              await transcriber.unavailability(locale: Locale(identifier: job.language)) == nil else { return nil }
        return transcriber.recognizer.rawValue
    }
}
