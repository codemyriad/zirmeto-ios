import Foundation
import Testing
import ZirmetoCore
@testable import ZirmetoEngine
import ZirmetoNotebook

extension TranscriptionJobTests {
    @Suite struct BodyLimit {
        private func step(_ h: Harness, _ recognizer: SpeechRecognizer, limit: Int64,
                          saved: [TranscriptSegment] = [], at doneMs: Int64 = 0, passages: [[DraftWord]] = []) -> WordsDecode {
            let language = "it-IT"
            let base = CheckpointState(source: "audio.m4a", signature: CheckpointState.signature(of: h.audioURL),
                                       model: recognizer.checkpointModel(language: language), segments: saved, doneMs: doneMs,
                                       totalMs: 70_000, elapsedMs: 0)
            let uptime = FakeUptime()
            return WordsDecode(base: base, noteID: h.noteID, resumeDoneMs: doneMs, recognizer: recognizer,
                               language: language, passages: passages, limits: .init(maxBodyBytes: limit),
                               checkpoints: h.checkpoints, stop: StopSignal(), events: { _ in }, uptimeMs: { uptime.next() })
        }

        @Test func aPauseCountsOnlyTheNewPartOfTheResumedSegmentAndIgnoresTentativeWords() async throws {
            let prior = TranscriptSegment(text: "Already saved", start: 0, end: 10)
            let crossing = TranscriptSegment(text: "saved now", start: 9, end: 12, words: [
                TimedWord(text: "saved", start: 9, end: 10), TimedWord(text: " now ", start: 11, end: 12)
            ])
            let tail = try #require(crossing.resumed(after: 10_000))
            let exact = TranscriptBudget.bytes([prior, tail], language: "it-IT")
            for limit in [exact, exact - 1] {
                let h = try await Harness()
                defer { try? FileManager.default.removeItem(at: h.root) }
                let decode = step(h, .appleSpeech, limit: limit, saved: [prior], at: 10_000)
                decode.handle(.finalized(prior))
                decode.handle(.volatile(TranscriptSegment(text: "working", start: 12, end: 15)))
                decode.handle(.finalized(crossing))
                decode.stopRequested(.pause(.user))
                if limit == exact {
                    #expect(h.checkpoints.saved.count == 1)
                    #expect(h.checkpoints.saved.first?.segments == [prior, tail])
                } else {
                    #expect(h.checkpoints.saved.isEmpty)
                }
            }
        }

        @Test func aSilentWhistleBatchAddsNoBodyBytesAndTheNextWordCanCrossTheLimit() async throws {
            let first = TranscriptSegment(text: "one", start: 1, end: 3)
            let second = TranscriptSegment(text: "two", start: 11, end: 14)
            let h = try await Harness()
            defer { try? FileManager.default.removeItem(at: h.root) }
            let decode = step(h, .whistle, limit: TranscriptBudget.bytes([first], language: "it-IT"))
            func send(_ seconds: Int, _ segments: [TranscriptSegment]) {
                let samples = 16_000 * seconds
                let state = WhistleCheckpoint(sourceFrame: Int64(samples), processedSamples: samples,
                                              doneSamples: samples, state: Data([1]))
                decode.handle(.whistleBatch(WhistleBatch(checkpoint: state, segments: segments, languages: ["it"])))
            }
            send(5, [first])
            send(10, [TranscriptSegment(text: "", start: 6, end: 7)])
            send(15, [second])
            #expect(h.checkpoints.saved.map(\.doneMs) == [5_000, 10_000])
            #expect(h.checkpoints.saved.last?.segments == [first])
            guard case .failed(.long) = decode.finish(.success(TranscriptionResult(segments: []))) else {
                Issue.record("The first over-limit batch should have ended the run")
                return
            }
        }

        @Test func aNewWindowReplacesEveryWordEvenWhenItsLengthDidNotChange() async throws {
            let h = try await Harness()
            defer { try? FileManager.default.removeItem(at: h.root) }
            let first = Word("", 0, 1000, "a")
            let limit = TranscriptBudget.bytes(TranscriptSegment.segments(of: [first]), language: "it-IT")
            let decode = step(h, .parakeet, limit: limit)
            for word in [first, Word("", 0, 1000, "ab")] {
                let position = RecognitionCheckpoint(start: 0, end: 16_000, position: 16_000)
                decode.handle(.window(TranscriptWindow(words: [word], recognition: position, inferenceMs: 2)))
            }
            guard case .failed(.long) = decode.finish(.success(TranscriptionResult(segments: []))) else {
                Issue.record("The replacement is one byte over the limit")
                return
            }
            #expect(h.checkpoints.saved.count == 1)
        }

        @Test func cohereCountsTheFinalWordsInsteadOfTheEarlierPassages() async throws {
            let final = TranscriptSegment(text: "arrival", start: 0, end: 70)
            let exact = TranscriptBudget.bytes([final], language: "it-IT")
            let provisional = DraftWord(speaker: "s1", startMs: 0, endMs: 20, text: "an earlier tentative draft")
            for limit in [exact, exact - 1] {
                let h = try await Harness()
                defer { try? FileManager.default.removeItem(at: h.root) }
                let decode = step(h, .cohereNano, limit: limit, passages: [[provisional]])
                decode.handle(.passages([TranscriptPassage(number: 0, words: [Word("s1", 0, 500, "now")])]))
                decode.handle(.progress(done: 70, total: 70))
                let ending = decode.finish(.success(TranscriptionResult(segments: [final])))
                switch ending {
                case .complete(let saved) where limit == exact:
                    #expect(saved.segments == [final])
                    #expect(h.checkpoints.saved.count == 1)
                case .failed(.long) where limit < exact:
                    #expect(h.checkpoints.saved.isEmpty)
                default:
                    Issue.record("The final transcript has to be counted on its own")
                }
            }
        }
    }
}
