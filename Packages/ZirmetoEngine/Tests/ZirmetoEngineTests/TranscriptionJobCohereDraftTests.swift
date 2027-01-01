import Foundation
import Synchronization
import Testing
import ZirmetoCore
@testable import ZirmetoEngine
import ZirmetoEngineTesting
import ZirmetoNotebook

extension TranscriptionJobTests {
    /// The draft of a Cohere run grows with each passage and changes nothing of what the run saves.
    @Suite struct CohereDraft {
        private static let script = ScriptedTranscriber.seventySeconds
        private static let whole: [DraftWord] = script.flatMap(\.draftWords)

        /// The passage with the words of one result of the script.
        private static func passage(_ number: Int) -> TranscriptPassage {
            TranscriptPassage(number: number, words: script[number].draftWords.map {
                Word($0.speaker, $0.startMs, $0.endMs, $0.text)
            })
        }

        /// The words of every draft the job showed that had any.
        private static func drafts(_ events: [JobEvent]) -> [[DraftWord]] {
            events.compactMap { event -> [DraftWord]? in
                guard case .windowDone(_, _, let words) = event, !words.isEmpty else { return nil }
                return words
            }
        }

        /// What the Note screen has after `events`.
        private static func phase(after events: [JobEvent]) -> JobPhase {
            var tracker = ProgressTracker()
            for (index, event) in events.enumerated() {
                tracker.apply(event, at: Int64(index) * 1_000)
                tracker.tick(at: Int64(index) * 1_000)
            }
            return tracker.phase
        }

        /// Reports the first `passages` of the script, then ends as `ending` does or with every word.
        private final class PassageTranscriber: Transcribing {
            let recognizer = SpeechRecognizer.cohereNano
            private let passages: Int
            private let ending: @Sendable () async throws -> Void

            init(passages: Int, ending: @escaping @Sendable () async throws -> Void = {}) {
                self.passages = passages; self.ending = ending
            }

            func transcribe(_ request: TranscriptionRequest,
                            events: @escaping @Sendable (TranscriptionEvent) -> Void) async throws -> TranscriptionResult {
                events(.progress(done: 0, total: 70))
                for number in 0..<passages {
                    events(.passages([CohereDraft.passage(number)]))
                    events(.progress(done: Double(number * 5 + 5), total: 70))
                }
                try await ending()
                try Task.checkCancellation()
                events(.progress(done: 70, total: 70))
                return TranscriptionResult(segments: CohereDraft.script, segmentation: "test", inferenceMs: 5,
                                           reportedLanguage: "en")
            }

            func assetStatus(locale: Locale) async -> ModelPartStatus { .ready }
            func installAssets(locale: Locale, progress: @escaping @Sendable (InstallProgress) -> Void) async throws {}
            func speechLanguages() async -> [SpeechLanguage] { [] }
        }

        private final class EventLog: Sendable {
            private let list = Mutex<[JobEvent]>([])
            var all: [JobEvent] { list.withLock { $0 } }
            func add(_ event: JobEvent) { list.withLock { $0.append(event) } }
        }

        /// The words step of a Cohere run, with a clock that moves only when told.
        private struct Step {
            let decode: WordsDecode
            let uptime = ManualUptime()
            let events = EventLog()

            init(_ h: Harness) {
                let uptime = uptime, events = events
                decode = WordsDecode(
                    base: CheckpointState(source: "audio.m4a", signature: CheckpointState.signature(of: h.audioURL),
                                          model: SpeechRecognizer.cohereNano.checkpointModel(language: ""), segments: [],
                                          doneMs: 0, totalMs: 70_000, elapsedMs: 0),
                    noteID: h.noteID, resumeDoneMs: 0, recognizer: .cohereNano, limits: h.limits,
                    checkpoints: h.checkpoints, stop: StopSignal(), events: { events.add($0) },
                    uptimeMs: { uptime.value })
                decode.handle(.progress(done: 0, total: 70))
            }

            /// Hands the step `passages` and the progress that shows them.
            func place(_ passages: [TranscriptPassage], done: TimeInterval) {
                decode.handle(.passages(passages))
                decode.handle(.progress(done: done, total: 70))
            }

            var drafts: [[DraftWord]] { CohereDraft.drafts(events.all) }
        }

        @Test func theFirstPassageReachesTheNoteWithItsOwnTentativeBoundaryBeforeATick() async throws {
            let step = Step(try await Harness())
            step.place([Self.passage(0)], done: 1)
            let first = Self.passageWords(0)
            let last = try #require(first.last)
            var tracker = ProgressTracker()
            tracker.apply(.started(JobStart(totalMs: 70_000, speakers: false, prints: false)), at: 0)
            for event in step.events.all { tracker.apply(event, at: 200) }
            guard case .transcribing(let progress, let draft) = tracker.phase else {
                Issue.record("Expected a live draft")
                return
            }
            #expect(draft.words == first)
            #expect(draft.tentativeFromMs == last.endMs - ProgressTracker.settleMs)
            #expect(progress.words == 0)
            tracker.tick(at: 1_000)
            guard case .transcribing(let updated, let shown) = tracker.phase else {
                Issue.record("Expected a progress update")
                return
            }
            #expect(updated.words == first.count)
            #expect(shown == draft)
        }

        @Test func theDraftGrowsAndTheRunSavesWhatItSavesWithoutOne() async throws {
            let plain = try await Harness(), h = try await Harness()
            #expect(await plain.run(using: PassageTranscriber(passages: 0)).outcome == .done)
            let (outcome, events) = await h.run(using: PassageTranscriber(passages: 14))
            #expect(outcome == .done)

            let drafts = Self.drafts(events)
            #expect(drafts.first?.count == 5)
            #expect(drafts.allSatisfy { $0 == Array(Self.whole.prefix($0.count)) })
            #expect(zip(drafts, drafts.dropFirst()).allSatisfy { $0.count <= $1.count })
            #expect(Set(drafts.map(\.count)) == Set((1...14).map { $0 * 5 }), "one draft for each passage")
            #expect(drafts.last == Self.whole)

            #expect(h.checkpoints.saved.count == 1, "only the complete words are saved")
            #expect(h.checkpoints.saved.map(\.wordsComplete) == plain.checkpoints.saved.map(\.wordsComplete))
            #expect(h.checkpoints.saved.map(\.segments) == plain.checkpoints.saved.map(\.segments))
            #expect(h.checkpoints.saved.map(\.inferenceMs) == plain.checkpoints.saved.map(\.inferenceMs))
            let note = await h.note(), expected = await plain.note()
            #expect(note?.transcript.flatMap(\.draftWords).map(\.text) == Self.whole.map(\.text))
            #expect(note?.transcript.map(\.text) == expected?.transcript.map(\.text))
            #expect(note?.versions?.count == expected?.versions?.count)
            #expect(note?.title == expected?.title)
        }

        @Test func aStopKeepsTheDraftOnScreenAndSavesNoWords() async throws {
            let h = try await Harness()
            let stop = StopSignal()
            let (outcome, events) = await h.run(stop: stop, using: PassageTranscriber(passages: 3) {
                stop.stop(.pause(.user))
                try await holdUntilTheJobCancels()
            })
            #expect(outcome == .paused(.user))
            guard case .stopping(let last?) = Self.phase(after: events) else {
                Issue.record("the job stops with what it showed")
                return
            }
            #expect(last.draft.words == Array(Self.whole.prefix(15)))
            #expect(h.checkpoints.saved.isEmpty)
            #expect(try h.files.load(h.noteID) == nil)
            #expect(await h.note()?.transcript.isEmpty == true)

            #expect(await h.run(using: PassageTranscriber(passages: 14)).outcome == .done)
            #expect(await h.note()?.transcript.flatMap(\.draftWords).map(\.text) == Self.whole.map(\.text))
        }

        @Test func aFailureLeavesNoWordsInTheNote() async throws {
            let h = try await Harness()
            let (outcome, events) = await h.run(using: PassageTranscriber(passages: 3) { throw JobFailure.timings })
            #expect(outcome == .failed(.timings))
            #expect(Self.drafts(events).last == Array(Self.whole.prefix(15)))
            #expect(h.checkpoints.saved.isEmpty)
            let note = await h.note()
            #expect(note?.transcript.isEmpty == true)
            #expect(note?.title == "Meeting")
        }

        @Test func aPassageTakesItsPlaceWheneverItComes() async throws {
            let step = Step(try await Harness())
            // The first words do not wait for the interval, the next ones do.
            step.place([Self.passage(0)], done: 5)
            #expect(step.drafts == [Self.passageWords(0)])
            step.place([Self.passage(2)], done: 15)
            #expect(step.drafts.count == 1)
            step.uptime.advance(1_000)
            step.decode.handle(.progress(done: 15, total: 70))
            #expect(step.drafts.last == Self.passageWords(0, 2), "the second is not waited for")

            step.uptime.advance(1_000)
            step.place([Self.passage(1)], done: 15)
            #expect(step.drafts.last == Self.passageWords(0, 1, 2))

            // The same passages again, as the pass after the scan reports them.
            step.uptime.advance(1_000)
            step.place([Self.passage(0), Self.passage(1), Self.passage(2)], done: 15)
            #expect(step.drafts.last == Self.passageWords(0, 1, 2))

            // Another backend's words for a passage replace those it had.
            step.uptime.advance(1_000)
            step.place([TranscriptPassage(number: 1, words: [Word("", 5_000, 5_800, "other")])], done: 15)
            #expect(step.drafts.last?.map(\.text) == Self.passageWords(0).map(\.text) + ["other"] + Self.passageWords(2).map(\.text))
            #expect(step.drafts.count == 5)
        }

        /// Cohere's progress after the scan can be behind the words it has placed.
        @Test func wordsAheadOfTheProgressAreSettled() async throws {
            let step = Step(try await Harness())
            step.place((0..<14).map { Self.passage($0) }, done: 20)
            let last = step.events.all.last
            #expect(last == .draft(words: Self.whole, tentativeFromMs: 69_800 - ProgressTracker.settleMs))
        }

        /// Three hours have thousands of passages, and each draft holds every word: the drafts follow the clock.
        @Test func thousandsOfPassagesMakeOneDraftASecond() async throws {
            let h = try await Harness()
            let step = Step(h)
            let count = 2_000
            for number in 0..<count {
                let words = (0..<15).map { index -> Word in
                    let start = Int64(number * 30 + index * 2)
                    return Word("", start, start + 1, "w\(index)")
                }
                step.uptime.advance(100)
                step.place([TranscriptPassage(number: number, words: words)], done: 70 * Double(number + 1) / Double(count))
            }
            let drafts = step.drafts
            #expect(drafts.count <= count / 10 + 1)
            #expect(drafts.count >= count / 10 - 1)
            #expect(zip(drafts, drafts.dropFirst()).allSatisfy { $0.count < $1.count })
            #expect(h.checkpoints.saved.isEmpty)

            // The result replaces the whole draft.
            guard case .complete(let state) = step.decode.finish(.success(TranscriptionResult(segments: Self.script))) else {
                Issue.record("the words are complete")
                return
            }
            #expect(state.segments == Self.script)
            #expect(step.drafts.last == Self.whole)
        }

        private static func passageWords(_ numbers: Int...) -> [DraftWord] {
            numbers.flatMap { script[$0].draftWords }
        }
    }
}
