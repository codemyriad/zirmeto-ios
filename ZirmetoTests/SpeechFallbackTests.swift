import XCTest
import ZirmetoEngine
import ZirmetoEngineTesting
import ZirmetoInference
import ZirmetoNotebook
@testable import Zirmeto

/// D-1662 / D-1665: Whistle is retired, so `SpeechFallback` re-routes stored Whistle jobs to the active selected
/// recognizer and never hands Parakeet or Cohere jobs over to Whistle.
final class SpeechFallbackTests: XCTestCase {
    private func job(recognizer: String?) -> Job {
        Job(noteID: UUID(), seq: 1, kind: .transcribe, language: "en-US", enqueuedAt: Date(), recognizer: recognizer)
    }

    func testRetiredWhistleJobReroutesToActiveSelectedRecognizer() async {
        let cohere = FakeTranscriber(.returns([], total: 1), recognizer: .cohereNano)
        let parakeet = FakeTranscriber(.returns([], total: 1), recognizer: .parakeet)
        let router = RoutedTranscriber(legacy: parakeet, candidates: [cohere, parakeet]) { .cohereNano }

        let target = await SpeechFallback.recognizer(for: job(recognizer: SpeechRecognizer.whistle.rawValue), transcriber: router)
        XCTAssertEqual(target, SpeechRecognizer.cohereNano.rawValue)
    }

    func testActiveRecognizersNeverFallBackToRetiredWhistle() async {
        let cohere = FakeTranscriber(.returns([], total: 1), recognizer: .cohereNano)
        let parakeet = FakeTranscriber(.returns([], total: 1), recognizer: .parakeet)
        let router = RoutedTranscriber(legacy: parakeet, candidates: [cohere, parakeet]) { .cohereNano }

        for id in [SpeechRecognizer.parakeet.rawValue, SpeechRecognizer.cohereNano.rawValue, SpeechRecognizer.appleSpeech.rawValue, nil] {
            let target = await SpeechFallback.recognizer(for: job(recognizer: id), transcriber: router)
            XCTAssertNil(target, "Non-Whistle job \(String(describing: id)) must not fall back to retired Whistle")
        }

        let unavailable = FakeUnavailableTranscriber(.model)
        let unavailableTarget = await SpeechFallback.recognizer(for: job(recognizer: SpeechRecognizer.whistle.rawValue), transcriber: unavailable)
        XCTAssertNil(unavailableTarget, "Unavailable active recognizer cannot take over")
    }
}
