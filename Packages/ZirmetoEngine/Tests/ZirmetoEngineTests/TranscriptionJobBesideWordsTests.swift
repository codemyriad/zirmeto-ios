import Foundation
import Synchronization
import Testing
import ZirmetoCore
import ZirmetoEngine
import ZirmetoEngineTesting
import ZirmetoNotebook

extension TranscriptionJobTests {
    /// The speakers told apart while a GPU recognizer decodes the words: both really overlap, the note is the one the
    /// two steps give in turn, the words never wait, and no model is released before both sides have ended.
    @Suite struct BesideWords {
        /// Every word of the 70 s script with the speaker of `OneVoice.twoSpeakers`.
        private static let expectedLabels: [String?] = Array(repeating: "a", count: 30) + Array(repeating: "b", count: 40)

        private static func labels(_ note: Note?) -> [String?] {
            note?.transcript.flatMap { segment in segment.words.map { _ in segment.speakerID } } ?? []
        }

        private static func words(_ note: Note?) -> [String] {
            note?.transcript.flatMap { $0.words.map { "\($0.text) \($0.start) \($0.end)" } } ?? []
        }

        @Test func bothRunAtOnceAndTheNoteIsTheOneTheyGiveInTurn() async throws {
            let inTurn = ListeningAnalyzer()
            let before = try await Harness(analyzer: inTurn)
            let (first, eventsInTurn) = await before.run(besideWords: { false }, using: GPUTranscriber())
            #expect(first == .done)
            #expect(inTurn.calls == ["analyze"])

            // Each side waits until the other has begun, so neither could finish if they took turns.
            let wordsBegan = Latch(), speakersBegan = Latch()
            let beside = ListeningAnalyzer(began: speakersBegan) { _ in await wordsBegan.wait() }
            let h = try await Harness(analyzer: beside)
            let (outcome, events) = await h.run(using: GPUTranscriber(began: wordsBegan) { _ in await speakersBegan.wait() })
            #expect(outcome == .done)
            #expect(beside.calls == ["listen", "heard", "analyze heard"])
            #expect(events.compactMap(\.stage).uniqued() == eventsInTurn.compactMap(\.stage).uniqued())

            let expected = await before.note(), note = await h.note()
            #expect(Self.labels(note) == Self.expectedLabels)
            #expect(Self.labels(note) == Self.labels(expected))
            #expect(Self.words(note) == Self.words(expected))
            #expect(note?.versions?.count == expected?.versions?.count)
            let diarization = try #require(h.provenance(of: note)?.speakerDiarization)
            #expect(diarization.turnCount == before.provenance(of: expected)?.speakerDiarization?.turnCount)
            #expect(diarization.minDurationOn == 0.15, "the turn policy of a finished file")
            #expect(beside.analyzedWords.map(\.text) == inTurn.analyzedWords.map(\.text), "the prints get the same words")
            #expect(!h.budget.isHeld)
            #expect(!h.files.exists(h.noteID))
        }

        @Test func theWordsAreSavedWhileTheSpeakersAreStillHeard() async throws {
            let speakersBegan = Latch(), speakersShown = Latch(), hearing = Latch()
            let analyzer = ListeningAnalyzer(began: speakersBegan) { _ in await hearing.wait() }
            let h = try await Harness(analyzer: analyzer)
            let transcriber = GPUTranscriber { _ in await speakersBegan.wait() }
            let running = Task {
                await h.run(using: transcriber, observe: { if $0.stage == .speakers { speakersShown.open() } })
            }
            await speakersShown.wait()
            let saved = await h.note()
            #expect(Self.words(saved).count == 70)
            OneVoice.expectOneVoice(saved)
            #expect(h.applied.isEmpty)
            #expect(h.budget.isHeld, "the diarizer is still loaded")

            hearing.open()
            let (outcome, events) = await running.value
            #expect(outcome == .done)
            #expect(Self.labels(await h.note()) == Self.expectedLabels)
            // The step starts at the half that was heard beside the words.
            let ranges = events.compactMap { event -> [Int64]? in
                if case .stageChanged(.speakers, let startMs, let endMs) = event { [startMs, endMs] } else { nil }
            }
            #expect(ranges == [[35_000, 35_000], [35_000, 70_000]])
        }

        /// The time left counts from what the recording gave, and from the start again when that was of no use.
        @Test func theSpeakerStepStartsAtWhatWasHeardDuringTheRecording() async throws {
            let analyzer = ListeningAnalyzer(reports: [.alreadyHeard(0.5), .analyzing(1), .alreadyHeard(0), .analyzing(0.5)])
            let h = try await Harness(analyzer: analyzer)
            let (outcome, events) = await h.run(besideWords: { false }, using: GPUTranscriber())
            #expect(outcome == .done)
            let ranges = events.compactMap { event -> [Int64]? in
                if case .stageChanged(.speakers, let startMs, let endMs) = event { [startMs, endMs] } else { nil }
            }
            #expect(ranges == [[0, 0], [35_000, 35_000], [35_000, 70_000], [0, 0], [0, 35_000]])
        }

        @Test(arguments: [StopRequest.pause(.system), .cancel])
        func aStopDuringTheWordsWaitsForTheDiarizerBeforeTheBudgetGoes(request: StopRequest) async throws {
            let speakersBegan = Latch(), nativeCall = Latch()
            let analyzer = ListeningAnalyzer(began: speakersBegan) { _ in await nativeCall.wait() }
            let h = try await Harness(analyzer: analyzer)
            let stop = StopSignal()
            let transcriber = GPUTranscriber { _ in
                await speakersBegan.wait()
                stop.stop(request)
                try await holdUntilTheJobCancels()
            }
            let running = Task { await h.run(stop: stop, using: transcriber).outcome }
            await speakersBegan.wait()
            // The next job's models load once the budget is free: the diarizer's call must be over by then.
            let budget = h.budget
            let next = Task { () -> Bool in
                try await budget.acquire()
                defer { budget.release() }
                return nativeCall.isOpen
            }
            await analyzer.cancelled.wait()
            #expect(budget.isHeld)
            nativeCall.open()
            let expected: JobOutcome = request == .cancel ? .cancelled : .paused(.system)
            #expect(await running.value == expected)
            #expect(try await next.value)
            #expect(analyzer.calls == ["listen"])
            #expect(Self.words(await h.note()).isEmpty)

            // A new run gives the words and the speakers of a run that was never stopped.
            #expect(await h.run(using: GPUTranscriber()).outcome == .done)
            #expect(Self.words(await h.note()).count == 70)
            #expect(Self.labels(await h.note()) == Self.expectedLabels)
        }

        @Test func aPauseAfterTheWordsKeepsThemAndResumesWithTheSpeakersAlone() async throws {
            let speakersShown = Latch(), stopping = Latch(), nativeCall = Latch()
            let analyzer = ListeningAnalyzer { _ in await nativeCall.wait() }
            let h = try await Harness(analyzer: analyzer)
            let stop = StopSignal()
            let running = Task {
                await h.run(stop: stop, using: GPUTranscriber(), observe: { event in
                    if event.stage == .speakers { speakersShown.open() }
                    if event == .stopping { stopping.open() }
                }).outcome
            }
            await speakersShown.wait()
            stop.stop(.pause(.user))
            await stopping.wait()
            await analyzer.cancelled.wait()
            #expect(h.budget.isHeld)
            nativeCall.open()
            #expect(await running.value == .paused(.user))
            #expect(!h.budget.isHeld)
            #expect(Self.words(await h.note()).count == 70)
            OneVoice.expectOneVoice(await h.note())
            #expect(try h.files.load(h.noteID)?.wordsComplete == true)

            let resumed = GPUTranscriber()
            #expect(await h.run(using: resumed).outcome == .done)
            #expect(resumed.attempts == 0, "the words are not decoded again")
            #expect(analyzer.calls == ["listen", "analyze"])
            #expect(Self.labels(await h.note()) == Self.expectedLabels)
        }

        @Test func aPassThatFailsIsMadeAgainAfterTheWords() async throws {
            let analyzer = ListeningAnalyzer { _ in throw JobFailure.speakers }
            let h = try await Harness(analyzer: analyzer)
            #expect(await h.run(using: GPUTranscriber()).outcome == .done)
            #expect(analyzer.calls == ["listen", "analyze"])
            #expect(Self.labels(await h.note()) == Self.expectedLabels)
        }

        @Test func speakersThatFailBothTimesKeepTheWords() async throws {
            let analyzer = ListeningAnalyzer(analysisFails: true) { _ in throw JobFailure.speakers }
            let h = try await Harness(analyzer: analyzer)
            #expect(await h.run(using: GPUTranscriber()).outcome == .done)
            let note = try #require(await h.note())
            #expect(Self.words(note).count == 70)
            #expect(note.speakerAnalysisFailure == .speakers)
            OneVoice.expectOneVoice(note)
            #expect(!h.budget.isHeld)
        }

        @Test(arguments: [JobFailure.memory, .model, .timings, .unknown])
        func wordsThatFailBesideTheDiarizerAreTriedOnceMoreAlone(failure: JobFailure) async throws {
            // The job knows a failed native decode only as an error of another type.
            let thrown: any Error = failure == .unknown ? NativeFailure() : failure
            let speakersBegan = Latch()
            let analyzer = ListeningAnalyzer(began: speakersBegan) { _ in try await holdUntilTheJobCancels() }
            let h = try await Harness(analyzer: analyzer)
            let transcriber = GPUTranscriber { attempt in
                guard attempt == 1 else {
                    #expect(!analyzer.isListening, "the diarizer is gone before the words are tried again")
                    return
                }
                await speakersBegan.wait()
                throw thrown
            }
            #expect(await h.run(using: transcriber).outcome == .done)
            #expect(transcriber.attempts == 2)
            #expect(analyzer.calls == ["listen", "analyze"])
            #expect(Self.labels(await h.note()) == Self.expectedLabels)

            // Alone from the start, the failure is the job's.
            let alone = try await Harness(analyzer: ListeningAnalyzer())
            let failing = GPUTranscriber { _ in throw thrown }
            #expect(await alone.run(besideWords: { false }, using: failing).outcome == .failed(failure))
            #expect(failing.attempts == 1)
        }

        @Test func wordsTriedAgainKeepTheDraftOnScreen() async throws {
            let speakersBegan = Latch()
            let analyzer = ListeningAnalyzer(began: speakersBegan) { _ in try await holdUntilTheJobCancels() }
            let h = try await Harness(analyzer: analyzer)
            // The second attempt reports none of the passages, as while it finds them in its cache.
            let transcriber = GPUTranscriber(passages: 3) { attempt in
                guard attempt == 1 else { return }
                await speakersBegan.wait()
                throw JobFailure.memory
            }
            let (outcome, events) = await h.run(using: transcriber)
            #expect(outcome == .done)
            #expect(transcriber.attempts == 2)
            let counts = events.compactMap { event -> Int? in
                switch event {
                case .windowDone(_, _, let words), .draft(let words, _): words.count
                default: nil
                }
            }
            #expect(zip(counts, counts.dropFirst()).allSatisfy { $0 <= $1 }, "no draft is empty or shorter than the one before")
            #expect(counts.uniqued() == [0, 5, 10, 15, 70])
            #expect(counts.filter { $0 == 15 }.count > 2, "the second attempt shows what the first one had")
            #expect(h.checkpoints.saved.allSatisfy { $0.wordsComplete }, "the draft is not saved")
            #expect(Self.words(await h.note()).count == 70)
        }

        @Test func wordsTriedAgainKeepThePassThatWasAlreadyOver() async throws {
            let analyzer = ListeningAnalyzer()
            let h = try await Harness(analyzer: analyzer)
            let transcriber = GPUTranscriber { attempt in
                guard attempt == 1 else { return }
                try await pollUntil { analyzer.calls.contains("heard") }
                throw JobFailure.timings
            }
            #expect(await h.run(using: transcriber).outcome == .done)
            #expect(transcriber.attempts == 2)
            #expect(analyzer.calls == ["listen", "heard", "analyze heard"])
            #expect(Self.labels(await h.note()) == Self.expectedLabels)
            #expect(!h.budget.isHeld)
        }

        @Test func wordsThatFallBackToTheProcessorHoldTheSpeakersUntilTheyAreDone() async throws {
            let held = Latch()
            let analyzer = ListeningAnalyzer { mayRun in
                try await pollUntil { !mayRun() }
                held.open()
                try await pollUntil(mayRun)
            }
            let h = try await Harness(analyzer: analyzer)
            let transcriber = GPUTranscriber(fallsBack: true) { _ in await held.wait() }
            #expect(await h.run(using: transcriber).outcome == .done)
            #expect(analyzer.calls == ["listen", "heard", "analyze heard"])
            #expect(Self.labels(await h.note()) == Self.expectedLabels)
        }

        @Test func aPhoneThatGetsHotHoldsTheSpeakersUntilTheWordsAreDone() async throws {
            let hot = Latch(), held = Latch()
            let analyzer = ListeningAnalyzer { mayRun in
                #expect(mayRun())
                hot.open()
                #expect(!mayRun())
                held.open()
                try await pollUntil(mayRun)
            }
            let h = try await Harness(analyzer: analyzer)
            let transcriber = GPUTranscriber { _ in await held.wait() }
            #expect(await h.run(besideWords: { !hot.isOpen }, using: transcriber).outcome == .done)
            #expect(analyzer.calls == ["listen", "heard", "analyze heard"], "nothing already heard is lost")
            #expect(Self.labels(await h.note()) == Self.expectedLabels)
        }

        @Test func theStepsTakeTurnsWithoutRoomForBoth() async throws {
            func calls(free: Bool = true, status: ModelPartStatus = .ready, memory: Int64? = nil,
                       allowed: Bool = true) async throws -> [String] {
                let analyzer = ListeningAnalyzer(status: status)
                let h = try await Harness(analyzer: analyzer)
                let outcome = await h.run(availableMemory: memory, besideWords: { allowed },
                                          using: GPUTranscriber(free: free)).outcome
                #expect(outcome == .done)
                #expect(Self.labels(await h.note()) == Self.expectedLabels)
                return analyzer.calls
            }
            #expect(try await calls(memory: SpeakersBesideWords.beforeStartBytes) == ["listen", "heard", "analyze heard"])
            #expect(try await calls(memory: SpeakersBesideWords.beforeStartBytes - 1) == ["analyze"])
            #expect(try await calls(allowed: false) == ["analyze"], "hot, or in Low Power Mode")
            #expect(try await calls(free: false) == ["analyze"], "words on the processor, or followed while recording")
            #expect(try await calls(status: .notDownloaded) == ["analyze"], "the download waits for the words, as before")
        }

        @Test func coheresInferenceTimeIsItsDecodeNotTheScanAroundIt() async throws {
            let uptime = ManualUptime()
            let h = try await Harness(analyzer: ListeningAnalyzer())
            let transcriber = GPUTranscriber { _ in uptime.advance(60_000) }
            #expect(await h.run(uptime: { uptime.value }, using: transcriber).outcome == .done)
            #expect(h.provenance(of: await h.note())?.inferenceMs == 5)
        }

        @Test func bothRunAtOnceOnlyWithPowerHeatAndCoresToSpare() {
            func allows(lowPower: Bool = false, thermal: ProcessInfo.ThermalState = .nominal, processors: Int = 6) -> Bool {
                SpeakersBesideWords.allows(lowPower: lowPower, thermal: thermal, activeProcessors: processors)
            }
            #expect(allows())
            #expect(allows(thermal: .fair, processors: 4))
            #expect(!allows(lowPower: true))
            #expect(!allows(thermal: .serious))
            #expect(!allows(thermal: .critical))
            #expect(!allows(processors: 3))
            #expect(SpeakersBesideWords.fits(availableBytes: nil))
        }
    }
}

/// Waits for `condition`, at most 30 s, whether or not the task is cancelled, as a native call runs on.
private func pollUntil(_ condition: @Sendable () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(30)
    while !condition() {
        guard ContinuousClock.now < deadline else {
            Issue.record("Timed out")
            throw CancellationError()
        }
        _ = await Task.detached { try? await Task.sleep(for: .milliseconds(5)) }.value
    }
}

/// What a native decode throws when it fails.
private struct NativeFailure: Error {}

/// Opens once.
private final class Latch: Sendable {
    private let state = Mutex(false)
    var isOpen: Bool { state.withLock { $0 } }
    func open() { state.withLock { $0 = true } }
    func wait() async { try? await pollUntil { self.isOpen } }
}

/// A Cohere run over the 70 s script that leaves the processor `free`, unless its model `fallsBack` to it. `decoding`
/// runs in each attempt before its words; the first attempt reports `passages` for the draft before that.
private final class GPUTranscriber: Transcribing {
    let recognizer = SpeechRecognizer.cohereNano
    private let free: Bool
    private let fallsBack: Bool
    private let passages: Int
    private let began: Latch
    private let decoding: @Sendable (_ attempt: Int) async throws -> Void
    private let count = Mutex(0)

    init(free: Bool = true, fallsBack: Bool = false, passages: Int = 0, began: Latch = Latch(),
         decoding: @escaping @Sendable (_ attempt: Int) async throws -> Void = { _ in }) {
        self.free = free; self.fallsBack = fallsBack; self.passages = passages; self.began = began
        self.decoding = decoding
    }

    var attempts: Int { count.withLock { $0 } }

    func leavesProcessorFree(url: URL, durationMs: Int64) async -> Bool { free }

    func transcribe(_ request: TranscriptionRequest,
                    events: @escaping @Sendable (TranscriptionEvent) -> Void) async throws -> TranscriptionResult {
        let attempt = count.withLock { count -> Int in
            count += 1
            return count
        }
        began.open()
        events(.progress(done: 0, total: 70))
        if fallsBack { events(.decodingOnProcessor) }
        for number in 0..<(attempt == 1 ? passages : 0) {
            let words = TranscriptionJobTests.ScriptedTranscriber.seventySeconds[number].draftWords.map {
                Word($0.speaker, $0.startMs, $0.endMs, $0.text)
            }
            events(.passages([TranscriptPassage(number: number, words: words)]))
            events(.progress(done: Double(number * 5 + 5), total: 70))
        }
        try await decoding(attempt)
        try Task.checkCancellation()
        events(.progress(done: 70, total: 70))
        return TranscriptionResult(segments: TranscriptionJobTests.ScriptedTranscriber.seventySeconds,
                                   segmentation: "test", inferenceMs: 5, reportedLanguage: "en")
    }

    func assetStatus(locale: Locale) async -> ModelPartStatus { .ready }
    func installAssets(locale: Locale, progress: @escaping @Sendable (InstallProgress) -> Void) async throws {}
    func speechLanguages() async -> [SpeechLanguage] { [] }
}

/// An analyzer that can listen before the words are known, and records what it was asked. `hearing` runs once half of
/// the file is heard.
private final class ListeningAnalyzer: SpeakerAnalyzing {
    typealias Hearing = @Sendable (_ mayRun: @escaping @Sendable () -> Bool) async throws -> Void

    /// Opens when a pass is cancelled while it hears.
    let cancelled = Latch()
    private let status: ModelPartStatus
    private let analysisFails: Bool
    private let reports: [SpeakerAnalysisEvent]
    private let began: Latch
    private let hearing: Hearing
    private let asked = Mutex<[String]>([])
    private let words = Mutex<[Word]>([])
    private let listening = Mutex(false)
    private static let analysis = SpeakerAnalysis(turns: TranscriptionJobTests.OneVoice.twoSpeakers.turns, prints: [],
                                                  elapsedMs: 5, turnPolicy: .shortReplies)

    /// `reports` is the progress of an analysis of the whole file.
    init(status: ModelPartStatus = .ready, analysisFails: Bool = false, reports: [SpeakerAnalysisEvent] = [],
         began: Latch = Latch(), hearing: @escaping Hearing = { _ in }) {
        self.status = status; self.analysisFails = analysisFails; self.reports = reports
        self.began = began; self.hearing = hearing
    }

    var calls: [String] { asked.withLock { $0 } }
    var analyzedWords: [Word] { words.withLock { $0 } }
    var isListening: Bool { listening.withLock { $0 } }

    private func record(_ call: String) { asked.withLock { $0.append(call) } }

    func listen(url: URL, mayRun: @escaping @Sendable () -> Bool,
                progress: @escaping @Sendable (Double) -> Void) async throws -> HeardSpeakers? {
        record("listen")
        listening.withLock { $0 = true }
        defer { listening.withLock { $0 = false } }
        progress(0.5)
        began.open()
        try await withTaskCancellationHandler {
            try await hearing(mayRun)
        } onCancel: {
            cancelled.open()
        }
        try Task.checkCancellation()
        progress(1)
        record("heard")
        return HeardSpeakers(windows: [], turns: [], elapsedMs: 5, diarizerThreads: 2, turnPolicy: .shortReplies)
    }

    func analyze(url: URL, words: [Word], heard: HeardSpeakers) async throws -> SpeakerAnalysis {
        record("analyze heard")
        return try finish(words)
    }

    func analyze(url: URL, words: [Word], allowDownload: Bool,
                 progress: @escaping @Sendable (SpeakerAnalysisEvent) -> Void) async throws -> SpeakerAnalysis {
        record("analyze")
        reports.forEach(progress)
        return try finish(words)
    }

    private func finish(_ given: [Word]) throws -> SpeakerAnalysis {
        words.withLock { $0 = given }
        if analysisFails { throw JobFailure.speakers }
        return Self.analysis
    }

    func modelStatus() async -> ModelPartStatus { status }
    func refreshModelStatus() async -> ModelPartStatus { status }
    func installModels(progress: @escaping @Sendable (InstallProgress) -> Void) async throws {}
    var modelInstallBytes: Int64 { 0 }
}
