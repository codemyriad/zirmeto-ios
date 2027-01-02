import ZirmetoCore
import ZirmetoEngine
import ZirmetoEngineTesting
import ZirmetoNotebook
import Foundation
import Synchronization
import Testing
@testable import ZirmetoInference

/// The speakers of a Cohere recording, heard behind its words (`RecordingSpeakerFollower`), and the pass after Stop that
/// goes on from them: the same turns, voice clips and prints as a pass over the whole file, whatever happened in
/// between. The stand-in diarizer gives wrong speakers when a window is left out, heard twice or continued from
/// another state.
@Suite(.serialized) struct RecordingSpeakerFollowerTests {
    /// Why the phone allows no live work for a while.
    enum Pause: CaseIterable, Sendable { case heat, lowPower, background, savedJob, memoryWarning }

    /// What the models did, in order, and the switches of the tests.
    private final class Shared: Sendable {
        private let log = Mutex<[String]>([])
        let available = Mutex<Int64>(2 << 30)
        /// The memory left once the word model has loaded.
        let afterLoad = Mutex<Int64?>(nil)
        let paused = Mutex<Pause?>(nil)
        let restoreFails = Mutex(false)
        let failAt = Mutex<Int64?>(nil)
        /// The memory the pass after Stop reads, one value after the other; the last one stays. Empty: not told.
        let afterStop = Mutex<[Int64]>([])
        /// Whether the speakers may be heard, asked by the follower.
        let onAsk = Mutex<(@Sendable () -> Bool)?>(nil)
        /// Called while the diarizer loads.
        let onOpen = Mutex<(@Sendable () -> Void)?>(nil)
        /// Called on the diarizer's thread at the start of each window.
        let onWindow = Mutex<(@Sendable (Int64) -> Void)?>(nil)

        var entries: [String] { log.withLock { $0 } }
        /// The starts of the windows the diarizer heard.
        var heard: [Int64] { entries.filter { $0.hasPrefix("hear ") }.compactMap { Int64($0.dropFirst(5)) } }
        var opened: [String] { entries.filter { $0.hasPrefix("open ") } }
        func add(_ entry: String) { log.withLock { $0.append(entry) } }
        func isPaused(_ pause: Pause) -> Bool { paused.withLock { $0 == pause } }
        func clear() { log.withLock { $0 = [] } }
    }

    /// One speaker until 35 s and another after it, whose first sound is a short reply at 5 s: only the later turn
    /// says who gave it.
    private static let speech = [DiarizerTurn(0, 35_000, 0), DiarizerTurn(5_000, 5_250, 1), DiarizerTurn(35_000, 600_000, 1)]

    /// Keeps its turns as the native diarizer's `shortReplies` policy does.
    private final class Listener: StreamingDiarizer {
        private let shared: Shared
        private var windows: Int
        private var standard: TurnHistory
        private var includingReplies: TurnHistory
        private(set) var elapsedMs: Int64

        init(_ shared: Shared, restored: DiarizerState?) {
            self.shared = shared
            windows = Int(restored?.cache.first ?? 0)
            standard = TurnHistory(restored?.shortReplies?.standard ?? [])
            includingReplies = TurnHistory(restored?.shortReplies?.includingReplies ?? [])
            elapsedMs = restored?.elapsedMs ?? 0
        }

        deinit { shared.add("closed") }

        var turns: [DiarizerTurn] {
            let confirmed = Set(standard.turns.map(\.speaker))
            return includingReplies.turns.filter { confirmed.contains($0.speaker) }
        }

        var state: DiarizerState {
            DiarizerState(cache: [Float(windows)], elapsedMs: elapsedMs, turns: turns,
                          shortReplies: .init(standard: standard.turns, includingReplies: includingReplies.turns))
        }

        func process(_ audio: PcmAudio, startMs: Int64) throws -> [DiarizerTurn] {
            shared.add("hear \(startMs)")
            let onWindow = shared.onWindow.withLock { $0 }
            onWindow?(startMs)
            if let failAt = shared.failAt.withLock({ $0 }), startMs >= failAt { throw JobFailure.speakers }
            var found = [DiarizerTurn(0, audio.durationMs, 7)]
            if Int64(windows) * 25_190 == startMs {
                found = RecordingSpeakerFollowerTests.speech.compactMap { turn in
                    let start = max(turn.startMs - startMs, 0), end = min(turn.endMs - startMs, audio.durationMs)
                    return end > start ? DiarizerTurn(start, end, turn.speaker) : nil
                }
            }
            windows += 1
            elapsedMs += 5
            let longer = found.filter { $0.endMs - $0.startMs > 300 }
            standard.add(longer, startMs: startMs)
            includingReplies.add(found, startMs: startMs)
            return longer
        }
    }

    private struct Consent: ModelConsentRecords {
        func consentAt() async -> Date? { nil }
        func recordConsent() async {}
        func recordDeclined() async {}
    }

    private struct Unused: ModelFetching {
        func fetch(_ model: ModelDescriptor, into directory: URL,
                   progress: @escaping @Sendable (Int64, Bool) -> Void) async throws { throw ModelError(.modelDownload) }
    }

    private struct Unlimited: StorageProbe {
        func availableBytes(at url: URL) -> Int64 { .max }
    }

    /// An analysis without the ids that are new in every run.
    private struct Found: Equatable {
        var turns: [String]
        var clips: [[PrintWindow]]
        var seconds: [Double]
    }

    /// A recording in a note folder, the models' stand-ins and what follows them.
    private struct Rig {
        let shared: Shared
        let root: URL
        let notes: URL
        let noteID = UUID()
        let url: URL
        let files: CheckpointFiles
        let budget = NativeBudget()
        let rate: Int
        let pcm: Data
        let transcriber: CohereTranscriber
        let analyzer: SpeakerAnalyzer
        let prints: FakeSpeakerEngines
        let words = (0..<65).map { Word("", Int64($0) * 1000 + 250, Int64($0) * 1000 + 550, "w\($0)") }

        init(rate: Int = 48_000, seconds: Int = 65) throws {
            let shared = Shared(), prints = FakeSpeakerEngines { _, _ in [] }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let notes = root.appendingPathComponent("notes", isDirectory: true)
            let models = root.appendingPathComponent("models", isDirectory: true)
            let folder = notes.appendingPathComponent(noteID.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            transcriber = try HeadStartPrecomputeTests.recordingCohere(root: models, onLoad: {
                shared.add("load")
                if let left = shared.afterLoad.withLock({ $0 }) { shared.available.withLock { $0 = left } }
            }, onDecode: { _ in shared.add("words") })
            for model in [ModelCatalog.diarization, ModelCatalog.voiceprint] {
                try HeadStartPrecomputeTests.installSparseModel(model, in: models)
            }
            let verifier = ModelVerifier { _, _, _ in "" }
            for model in ModelCatalog.all { verifier.markVerified(model, in: models) }
            let repository = ModelRepository(root: models, consent: Consent(), fetcher: Unused(), verifier: verifier)
            let installer = PinnedModelInstaller(models: repository, storage: Unlimited(), online: { true })
            let runtime = SpeakerRuntime(linked: true, makeDiarizer: { _, restored, _, policy in
                if let restored, restored.shortReplies == nil || shared.restoreFails.withLock({ $0 }) { throw JobFailure.model }
                shared.add("open \(Int(restored?.cache.first ?? 0)) \(policy)")
                let onOpen = shared.onOpen.withLock { $0 }
                onOpen?()
                return Listener(shared, restored: restored)
            }, prints: { _, audio, windows, active in try prints.prints(audio, windows: windows, active: active) })
            analyzer = SpeakerAnalyzer(models: SpeakerModels(repository: repository, installer: installer), runtime: runtime,
                                       availableMemory: {
                                           shared.afterStop.withLock { $0.count > 1 ? $0.removeFirst() : $0.first }
                                       }, thread: .speech)
            self.shared = shared; self.prints = prints; self.root = root; self.notes = notes; self.rate = rate
            url = folder.appendingPathComponent("capture.caf")
            files = CheckpointFiles(noteDirectory: { notes.appendingPathComponent($0.uuidString, isDirectory: true) })
            pcm = RecordingSpeakerFollowerTests.pcm(seconds: seconds, rate: rate)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        var saved: RecordedSpeakers? { RecordedSpeakers.load(from: RecordedSpeakers.defaultURL(forAudioURL: url)) }

        /// The recording's first `seconds`, still growing.
        func record(seconds: Int) throws {
            try RecordingSpeakerFollowerTests.writeCAF(to: url, rate: rate, pcm: pcm.prefix(seconds * rate * 2), finalized: false)
        }

        func finish(_ audio: Data? = nil) throws {
            try RecordingSpeakerFollowerTests.writeCAF(to: url, rate: rate, pcm: audio ?? pcm, finalized: true)
        }

        /// Adds `seconds` of the recording to the growing file.
        var append: @Sendable (Range<Int>) -> Void {
            { [url, pcm, rate] seconds in
                guard let handle = try? FileHandle(forWritingTo: url) else { return }
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: pcm[(seconds.lowerBound * rate * 2)..<(seconds.upperBound * rate * 2)])
            }
        }

        func follower(identify: Bool = true, physicalMemory: UInt64 = 8 << 30) -> CAFPrefixPrecomputer {
            let shared = shared, analyzer = analyzer, transcriber = transcriber
            return CAFPrefixPrecomputer(
                checkpoints: files, budget: budget, mode: { .transcribeWhileRecording }, engine: { .cohere(transcriber) },
                pressure: .init(isAppActive: { !shared.isPaused(.background) },
                                thermalState: { shared.isPaused(.heat) ? .serious : .nominal },
                                availableMemory: { shared.available.withLock { $0 } },
                                hasForegroundSavedJob: { shared.isPaused(.savedJob) },
                                isLowPowerModeEnabled: { shared.isPaused(.lowPower) },
                                physicalMemory: { physicalMemory },
                                isMemoryWarningActive: { shared.isPaused(.memoryWarning) }),
                recordingSpeakers: {
                    let onAsk = shared.onAsk.withLock { $0 }
                    guard identify, onAsk?() ?? true else { return nil }
                    return await analyzer.recordingEngines()
                },
                pollInterval: .seconds(60)
            )
        }

        /// The speaker step after Stop.
        func analyze(_ audio: URL? = nil,
                     progress: @escaping @Sendable (SpeakerAnalysisEvent) -> Void = { _ in }) async throws -> Found {
            found(try await analyzer.analyze(url: audio ?? url, words: words, allowDownload: false, progress: progress))
        }

        func found(_ analysis: SpeakerAnalysis) -> Found {
            func slot(_ id: String) -> Substring { id.split(separator: "_").last ?? "" }
            let clips = prints.printRequests.last ?? [:]
            return Found(turns: analysis.turns.map { "\(slot($0.speakerID)) \($0.start) \($0.end)" },
                         clips: clips.sorted { slot($0.key) < slot($1.key) }.map(\.value),
                         seconds: analysis.prints.sorted { slot($0.speakerID) < slot($1.speakerID) }.map(\.speechSeconds))
        }

        /// The same audio in a folder without any earlier work.
        func wholeFile() async throws -> Found {
            let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let copy = folder.appendingPathComponent("capture.caf")
            try FileManager.default.copyItem(at: url, to: copy)
            return try await analyze(copy)
        }
    }

    private static func pcm(seconds: Int, rate: Int) -> Data {
        var data = Data(capacity: seconds * rate * 2)
        for second in 0..<seconds {
            // Another level in each second: a phrase that sounded exactly like an earlier one comes from the raw cache.
            let amplitude = Double(second + 5) / 200
            for frame in 0..<rate {
                // A burst in each second, and enough silence after it to close the phrase.
                let speaking = frame >= rate / 4 && frame < rate * 11 / 20
                let value = speaking ? sin(2 * Double.pi * 1_000 * Double(frame) / Double(rate)) * amplitude : 0
                withUnsafeBytes(of: Int16((value * 32_767).rounded()).littleEndian) { data.append(contentsOf: $0) }
            }
        }
        return data
    }

    private static func writeCAF(to url: URL, rate: Int, pcm: Data, finalized: Bool) throws {
        var out = Data()
        func append(_ value: some FixedWidthInteger) {
            withUnsafeBytes(of: value.bigEndian) { out.append(contentsOf: $0) }
        }
        out.append(contentsOf: "caff".utf8)
        out.append(contentsOf: [0, 1, 0, 0])
        out.append(contentsOf: "desc".utf8)
        append(Int64(32))
        append(Double(rate).bitPattern)
        out.append(contentsOf: "lpcm".utf8)
        for value: UInt32 in [2, 2, 1, 1, 16] { append(value) }
        out.append(contentsOf: "data".utf8)
        append(finalized ? Int64(pcm.count + 4) : Int64(-1))
        append(UInt32(0))
        out.append(pcm)
        try out.write(to: url)
    }

    // MARK: - The same speakers

    @Test func afterStopOnlyTheRestIsHeardAndTheSpeakersAreThoseOfTheWholeFile() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        try rig.record(seconds: 60)
        await rig.follower().runOnce(noteID: rig.noteID, captureURL: rig.url)
        #expect(rig.shared.heard == [0, 25_190])
        #expect(rig.shared.opened == ["open 0 shortReplies"])
        #expect(rig.shared.entries.last == "closed")
        #expect(!rig.budget.isHeld)

        try rig.finish()
        rig.shared.clear()
        let events = Mutex<[SpeakerAnalysisEvent]>([])
        let found = try await rig.analyze { event in events.withLock { $0.append(event) } }
        #expect(rig.shared.heard == [50_380])
        #expect(rig.shared.opened == ["open 2 shortReplies"])
        let reported = events.withLock { $0 }
        #expect(reported.count == 2)
        if case .alreadyHeard(let fraction)? = reported.first { #expect(fraction > 0.8 && fraction < 0.81) } else {
            Issue.record("the time left must not count what was heard before")
        }

        // Beside the words, too.
        rig.shared.clear()
        let heard = try #require(try await rig.analyzer.listen(url: rig.url, mayRun: { true }, progress: { _ in }))
        let beside = rig.found(try await rig.analyzer.analyze(url: rig.url, words: rig.words, heard: heard))
        #expect(rig.shared.heard == [50_380])

        rig.shared.clear()
        let whole = try await rig.wholeFile()
        #expect(rig.shared.heard == [0, 25_190, 50_380])
        #expect(found == whole)
        #expect(beside == whole)
        #expect(whole.turns.contains("2 5.0 5.25"), "a reply before the save, confirmed by a turn after 35 s")
        #expect(whole.clips.count == 2)
    }

    @Test func aRecordingThatEndsWithAWindowNeedsNoDiarizerAndMoreWindowsThanItHasAreRefused() async throws {
        let rig = try Rig(rate: 16_000, seconds: 30)
        defer { rig.remove() }
        try rig.record(seconds: 30)
        await rig.follower().runOnce(noteID: rig.noteID, captureURL: rig.url)
        #expect(rig.shared.heard == [0])
        try rig.finish(rig.pcm.prefix(SpeakerBudget.fileWindowSamples * 2))
        let whole = try await rig.wholeFile()

        rig.shared.clear()
        #expect(try await rig.analyze() == whole)
        #expect(rig.shared.entries.isEmpty)

        let saved = try #require(rig.saved)
        try RecordedSpeakers(windows: saved.windows + saved.windows, state: saved.state)
            .save(to: RecordedSpeakers.defaultURL(forAudioURL: rig.url))
        #expect(try await rig.analyze() == whole)
        #expect(rig.shared.heard == [0])
    }

    /// The whole way: a growing file, Stop, and the job with its words, speakers and note.
    @Test func theNoteIsTheOneOfARecordingWithoutLiveWork() async throws {
        var notes: [[DraftWord]] = []
        for live in [true, false] {
            let rig = try Rig()
            defer { rig.remove() }
            let store = try NoteStore(root: rig.notes)
            var note = Note(id: rig.noteID, title: "Meeting", audioFilename: "capture.caf")
            note.duration = 65
            try await store.save(note)
            if live {
                try rig.record(seconds: 60)
                let follower = rig.follower()
                await follower.runOnce(noteID: rig.noteID, captureURL: rig.url)
                #expect(follower.hasPrecomputeCheckpoint(for: rig.noteID), "Stop keeps the recording as it is")
            }
            try rig.finish()
            rig.shared.clear()
            let runner = TranscriptionJob(
                notes: store, transcriber: rig.transcriber, analyzer: rig.analyzer, checkpoints: rig.files,
                provenance: ProvenanceFiles(notes: store), host: Host(store: store), clock: SystemClock(),
                budget: rig.budget, availableMemory: { 2 << 30 })
            let job = Job(noteID: rig.noteID, seq: 1, kind: .transcribe, state: .running, language: "", enqueuedAt: Date(),
                          recognizer: SpeechRecognizer.cohereNano.rawValue)
            let outcome = await runner.run(job, stop: StopSignal()) { _ in }
            #expect(outcome == .done)
            #expect(rig.shared.heard == (live ? [50_380] : [0, 25_190, 50_380]))
            #expect(!rig.budget.isHeld)
            #expect(!FileManager.default.fileExists(atPath: rig.files.directory(for: rig.noteID).path))
            let saved = try #require(await store.note(rig.noteID))
            notes.append(saved.transcript.flatMap(\.draftWords).map { word in
                var word = word
                word.speaker = String(word.speaker.split(separator: "_").last ?? "")
                return word
            })
        }
        #expect(notes[0] == notes[1])
        #expect(Set(notes[0].map(\.speaker)) == ["1", "2"])
    }

    private struct Host: TranscriptionJobHost {
        let store: NoteStore

        func jobSettings() async -> JobSettings {
            JobSettings(allowSpeechDownload: false, identifySpeakers: true, allowSpeakerDownload: false)
        }

        func applySpeakers(_ analysis: SpeakerAnalysis, to noteID: UUID, generation: Int) async throws {
            _ = try await store.mutate(noteID) { note in
                note.transcript = CohereFinal.normalizeQuotes(SpeakerAttribution.assign(note.transcript, turns: analysis.turns))
            }
        }
    }

    // MARK: - Words first

    @Test func theWordsComeBeforeEveryWindow() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        try rig.record(seconds: 60)
        let append = rig.append
        // Three more seconds arrive while the first window is heard.
        rig.shared.onWindow.withLock { $0 = { startMs in if startMs == 0 { append(60..<63) } } }
        await rig.follower().runOnce(noteID: rig.noteID, captureURL: rig.url)
        let entries = rig.shared.entries
        let first = try #require(entries.firstIndex(of: "hear 0"))
        let second = try #require(entries.firstIndex(of: "hear 25190"))
        #expect(entries.first == "load", "the word model has its memory first")
        #expect(entries[..<first].filter { $0 == "words" }.count >= 58)
        let between = entries[(first + 1)..<second]
        #expect(between.count >= 2 && between.allSatisfy { $0 == "words" })
        #expect(entries[second...].allSatisfy { $0 != "words" })
    }

    // MARK: - Hearing one copied window beside new words

    private func ready(_ rig: Rig) async throws -> RecordingSpeakerFollower {
        let available = await rig.analyzer.recordingEngines()
        let engines = try #require(available)
        return try #require(RecordingSpeakerFollower(
            engines: engines, fileURL: RecordedSpeakers.defaultURL(forAudioURL: rig.url), sampleRate: rig.rate
        ))
    }

    @Test(.timeLimit(.minutes(1)))
    func wordsCanUseTheReaderDuringOneWindowAndStopJoinsIt() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        try rig.record(seconds: 60)
        let reader = try LiveCAFReader(url: rig.url)
        defer { reader.close() }
        let cancel = CancelFlag(), wake = WakeSignal()
        let epoch = wake.currentEpoch()
        let follower = try await ready(rig)
        let entered = LiveTranscriptionGuardTests.EventGate(), native = DispatchSemaphore(value: 0)
        rig.shared.onWindow.withLock { $0 = { _ in entered.signal(); native.wait() } }
        let safe = try reader.safeThroughFrame()
        let first = await follower.step(reader, through: safe, cancel: cancel, wake: wake) { _ in true }
        await entered.wait()
        #expect(first == .waiting)
        #expect(follower.isOpen)
        // The diarizer is still inside process(). The words can use both their thread and the same reader.
        rig.append(60..<63)
        let after = try reader.safeThroughFrame()
        let block = try await InferenceThread.recording.run {
            try reader.readFloats(fromFrame: safe, frameCount: after - safe)
        }
        let again = await follower.step(reader, through: after, cancel: cancel, wake: wake) { _ in true }
        #expect(block.count == 3 * rig.rate)
        #expect(again == .waiting)
        #expect(wake.currentEpoch() == epoch)
        #expect(rig.shared.heard == [0])
        cancel.set()
        native.signal()
        await follower.close()
        #expect(wake.currentEpoch() != epoch)
        #expect(!follower.isOpen)
        #expect(rig.shared.heard == [0])
        #expect(rig.shared.entries.last == "closed")
        #expect(rig.saved?.windows.count == 1)
        rig.shared.onWindow.withLock { $0 = nil }
        try rig.finish()
        let whole = try await rig.wholeFile()
        #expect(try await rig.analyze() == whole)
    }

    @Test(arguments: [false, true])
    func aFinishedWindowReportsItsResultExactlyOnce(fails: Bool) async throws {
        let rig = try Rig()
        defer { rig.remove() }
        try rig.record(seconds: 60)
        let reader = try LiveCAFReader(url: rig.url)
        defer { reader.close() }
        let cancel = CancelFlag(), wake = WakeSignal()
        let epoch = wake.currentEpoch()
        let follower = try await ready(rig)
        if fails { rig.shared.failAt.withLock { $0 = 0 } }
        let safe = try reader.safeThroughFrame()
        let first = await follower.step(reader, through: safe, cancel: cancel, wake: wake) { _ in true }
        #expect(first == .waiting)
        try await InferenceThread.speakers.run {}
        #expect(wake.currentEpoch() != epoch)
        let result = await follower.step(reader, through: safe, cancel: cancel, wake: wake) { _ in true }
        #expect(result == (fails ? .failed : .advanced))
        #expect(follower.isOpen == !fails)
        if !fails {
            let later = await follower.step(reader, through: safe, cancel: cancel) { _ in true }
            #expect(later == .advanced)
        }
        await follower.close()
        #expect(rig.shared.heard == (fails ? [0] : [0, 25_190]))
        #expect(rig.shared.entries.last == "closed")
        #expect((rig.saved?.windows.count ?? 0) == (fails ? 0 : 2))
    }

    // MARK: - Interruptions

    @Test(.timeLimit(.minutes(1)))
    func aPauseDuringAWindowKeepsItAndNothingIsHeardTwice() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        try rig.record(seconds: 60)
        let entered = LiveTranscriptionGuardTests.EventGate(), native = DispatchSemaphore(value: 0)
        rig.shared.onWindow.withLock { $0 = { _ in entered.signal(); native.wait() } }
        let follower = rig.follower()
        follower.start(noteID: rig.noteID, captureURL: rig.url)
        await entered.wait()
        follower.suspend()
        #expect(rig.budget.isHeld, "the diarizer is still loaded")
        native.signal()
        await follower.stop(noteID: rig.noteID)
        #expect(!rig.budget.isHeld)
        #expect(rig.shared.heard == [0])
        #expect(rig.shared.entries.last == "closed")
        #expect(rig.saved?.windows.count == 1)

        rig.shared.onWindow.withLock { $0 = nil }
        rig.append(60..<62)
        await follower.runOnce(noteID: rig.noteID, captureURL: rig.url)
        #expect(rig.shared.heard == [0, 25_190])
        #expect(rig.shared.opened == ["open 0 shortReplies", "open 1 shortReplies"])
        // New words, but no full window: no diarizer in memory for nothing.
        rig.append(62..<64)
        await follower.runOnce(noteID: rig.noteID, captureURL: rig.url)
        #expect(rig.shared.entries.filter { $0 == "load" }.count == 3)
        #expect(rig.shared.opened.count == 2)

        try rig.finish()
        let found = try await rig.analyze()
        #expect(rig.shared.heard == [0, 25_190, 50_380])
        let whole = try await rig.wholeFile()
        #expect(found == whole)
    }

    @Test(.timeLimit(.minutes(1)))
    func aStopWhileTheDiarizerLoadsHearsNoWindow() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        try rig.record(seconds: 60)
        let entered = LiveTranscriptionGuardTests.EventGate(), native = DispatchSemaphore(value: 0)
        rig.shared.onOpen.withLock { $0 = { entered.signal(); native.wait() } }
        let follower = rig.follower()
        follower.start(noteID: rig.noteID, captureURL: rig.url)
        await entered.wait()
        follower.suspend()
        native.signal()
        await follower.stop(noteID: rig.noteID)
        #expect(rig.shared.opened.count == 1)
        #expect(rig.shared.heard.isEmpty)
        #expect(rig.shared.entries.last == "closed")
        #expect(!rig.budget.isHeld)
    }

    @Test func replacingTheFileAtTheSameURLLoadsTheLaterSpeakerState() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent(RecordedSpeakers.filename)
        func save(_ count: Int) throws -> RecordedSpeakers {
            let windows = (0..<count).map { RecordedSpeakers.Window(pcmSha256: String($0), turns: []) }
            let state = DiarizerState(cache: [Float(count)], elapsedMs: Int64(count * 25_190), turns: [])
            let value = RecordedSpeakers(windows: windows, state: state)
            try value.save(to: file)
            return value
        }
        let first = try save(4)
        let size = try #require(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        #expect(RecordedSpeakers.load(from: file) == first)
        let next = try save(8)
        let bytes = try Data(contentsOf: file)
        try #require(bytes.count != size)
        #expect(RecordedSpeakers.load(from: file) == next)

        // A larger replacement must still respect the size limit.
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(RecordedSpeakers.maximumBytes + 1))
        #expect(RecordedSpeakers.load(from: file) == nil)
    }

    /// Count all the windows written, including Stop. Four windows at a time
    /// forever would write four times as much history for twice the recording.
    @Test func speakerHistoryWritesStayBoundedOverElevenHours() {
        func historyWritten(_ count: Int) -> Int {
            var last = 0, total = 0
            for n in 1...count {
                let pending = n - last
                if RecordingSpeakerFollower.shouldSave(windows: n, unsaved: pending) {
                    #expect(pending >= 4)
                    #expect(n <= 100 * pending)
                    total += n
                    last = n
                }
                #expect(n - last <= 3 || 100 * (n - last) < n)
            }
            return total + (last < count ? count : 0)
        }
        #expect(historyWritten(400) == 20_200)
        let half = historyWritten(785)
        let full = historyWritten(1_570)
        #expect(2 * full < 5 * half)
        #expect(full <= 101 * 1_570)
    }

    /// A short recording can lose at most the last three unsaved windows if the app exits abruptly.
    @Test func everyFourthWindowIsSavedDuringThePass() async throws {
        let rig = try Rig(rate: 16_000, seconds: 129)
        defer { rig.remove() }
        try rig.record(seconds: 129)
        let url = rig.url, saved = Mutex<[Int]>([])
        rig.shared.onWindow.withLock {
            $0 = { _ in
                let file = RecordedSpeakers.load(from: RecordedSpeakers.defaultURL(forAudioURL: url))
                saved.withLock { $0.append(file?.windows.count ?? 0) }
            }
        }
        await rig.follower().runOnce(noteID: rig.noteID, captureURL: url)
        #expect(saved.withLock { $0 } == [0, 0, 0, 0, 4])
        #expect(rig.saved?.windows.count == 5)
    }

    /// The model's download ends during the recording.
    @Test(.timeLimit(.minutes(1)))
    func speakersThatBecomePossibleDuringAPassAreHeardInIt() async throws {
        let rig = try Rig(rate: 16_000, seconds: 95)
        defer { rig.remove() }
        try rig.record(seconds: 60)
        let append = rig.append, follower = rig.follower(), asked = Mutex(0)
        let third = LiveTranscriptionGuardTests.EventGate()
        rig.shared.onAsk.withLock {
            $0 = { [weak follower] in
                let count = asked.withLock { $0 += 1; return $0 }
                guard count == 1 else { return true }
                append(60..<95)
                follower?.wake()
                return false
            }
        }
        rig.shared.onWindow.withLock { $0 = { startMs in if startMs == 50_380 { third.signal() } } }
        follower.start(noteID: rig.noteID, captureURL: rig.url)
        await third.wait()
        await follower.stop(noteID: rig.noteID)
        #expect(asked.withLock { $0 } == 2, "once for every 30 s, not at every look at the file")
        #expect(rig.shared.heard == [0, 25_190, 50_380])
    }

    @Test func identifySpeakersTurnedOffDuringAPassReleasesTheDiarizer() async throws {
        let rig = try Rig(rate: 16_000, seconds: 95)
        defer { rig.remove() }
        try rig.record(seconds: 60)
        let append = rig.append, asked = Mutex(0)
        rig.shared.onAsk.withLock { $0 = { asked.withLock { $0 += 1; return $0 == 1 } } }
        rig.shared.onWindow.withLock { $0 = { _ in append(60..<95) } }
        await rig.follower().runOnce(noteID: rig.noteID, captureURL: rig.url)
        #expect(asked.withLock { $0 } == 2)
        #expect(rig.shared.heard == [0])
        #expect(rig.shared.entries.last == "closed")
    }

    @Test func aDiarizerThatFailsDuringTheRecordingLeavesTheWordsAloneAndTheSpeakersToStop() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        try rig.record(seconds: 60)
        let append = rig.append
        rig.shared.failAt.withLock { $0 = 25_190 }
        rig.shared.onWindow.withLock { $0 = { startMs in if startMs > 0 { append(60..<63) } } }
        let follower = rig.follower()
        await follower.runOnce(noteID: rig.noteID, captureURL: rig.url)
        #expect(rig.shared.entries.last == "words")
        #expect(rig.saved == nil, "a state that half a window may have changed is not kept")
        rig.shared.failAt.withLock { $0 = nil }
        await follower.runOnce(noteID: rig.noteID, captureURL: rig.url)
        #expect(rig.shared.heard == [0, 25_190], "not tried again in this recording")

        try rig.finish()
        rig.shared.onWindow.withLock { $0 = nil }
        let found = try await rig.analyze()
        let whole = try await rig.wholeFile()
        #expect(found == whole)
    }

    @Test(.timeLimit(.minutes(1)))
    func aStopOfTheJobIsNoReasonToHearTheWholeFile() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        try rig.record(seconds: 60)
        await rig.follower().runOnce(noteID: rig.noteID, captureURL: rig.url)
        try rig.finish()
        rig.shared.clear()
        let entered = LiveTranscriptionGuardTests.EventGate(), native = DispatchSemaphore(value: 0)
        rig.shared.onWindow.withLock { $0 = { _ in entered.signal(); native.wait() } }
        let analyzer = rig.analyzer, url = rig.url, words = rig.words
        let running = Task { try await analyzer.analyze(url: url, words: words, allowDownload: false) { _ in } }
        await entered.wait()
        running.cancel()
        native.signal()
        await #expect(throws: CancellationError.self) { try await running.value }
        #expect(rig.shared.heard == [50_380])
    }

    /// The diarizer loads only once the recorded windows are compared, and the memory may be gone by then.
    @Test func afterStopTheMemoryIsCheckedAgainWhenTheDiarizerLoads() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        try rig.record(seconds: 60)
        await rig.follower().runOnce(noteID: rig.noteID, captureURL: rig.url)
        try rig.finish()
        rig.shared.clear()
        let limit = SpeakerMemory.beforeDiarizerBytes
        rig.shared.afterStop.withLock { $0 = [limit, limit - 1] }
        await #expect(throws: JobFailure.memory) { _ = try await rig.analyze() }
        rig.shared.afterStop.withLock { $0 = [limit, limit - 1] }
        await #expect(throws: JobFailure.memory) {
            _ = try await rig.analyzer.listen(url: rig.url, mayRun: { true }, progress: { _ in })
        }
        #expect(rig.shared.entries.isEmpty, "neither the rest nor the whole file")
    }

    // MARK: - Stale work

    enum Stale: CaseIterable, Sendable {
        case changedStart, changedEnd, shorterAudio, otherModel, otherVersion, unreadable, notRestored
    }

    @Test(arguments: Stale.allCases)
    func workThatDoesNotFitIsNeverUsed(_ stale: Stale) async throws {
        let rig = try Rig()
        defer { rig.remove() }
        try rig.record(seconds: 60)
        await rig.follower().runOnce(noteID: rig.noteID, captureURL: rig.url)
        let saved = try #require(rig.saved), file = RecordedSpeakers.defaultURL(forAudioURL: rig.url)
        #expect(saved.windows.count == 2)
        var finished = rig.pcm
        func change(second: Int) {
            for frame in 0..<100 { finished[second * rig.rate * 2 + frame * 2 + 1] ^= 0x10 }
        }
        switch stale {
        case .changedStart: change(second: 10)
        case .changedEnd: change(second: 40)
        case .shorterAudio: finished = Data(finished.prefix(40 * rig.rate * 2))
        case .otherModel: try RecordedSpeakers(windows: saved.windows, state: saved.state, model: "another").save(to: file)
        case .otherVersion:
            try RecordedSpeakers(windows: saved.windows, state: saved.state, version: RecordedSpeakers.currentVersion + 1)
                .save(to: file)
        case .unreadable: try Data("damaged".utf8).write(to: file)
        case .notRestored: rig.shared.restoreFails.withLock { $0 = true }
        }
        try rig.finish(finished)
        rig.shared.clear()
        let found = try await rig.analyze()
        let heard = rig.shared.heard
        #expect(heard == (stale == .shorterAudio ? [0, 25_190] : [0, 25_190, 50_380]))
        let whole = try await rig.wholeFile()
        #expect(found == whole)
    }

    @Test func damageToTheSpeakerCacheWithUnchangedAudioRepeatsTheWholePass() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        try rig.record(seconds: 60)
        await rig.follower().runOnce(noteID: rig.noteID, captureURL: rig.url)
        let saved = try #require(rig.saved)
        try #require(saved.state.cache == [2])

        // One bit of the stand-in's saved window count changes. The value still decodes
        // as a float, and the recording and both audio checksums are untouched.
        let file = RecordedSpeakers.defaultURL(forAudioURL: rig.url)
        var bytes = try Data(contentsOf: file)
        let original = DiarizerState.bytes(saved.state.cache).base64EncodedData()
        let damaged = DiarizerState.bytes([0]).base64EncodedData()
        let range = try #require(bytes.range(of: original))
        bytes.replaceSubrange(range, with: damaged)
        try bytes.write(to: file)
        #expect(rig.saved == nil, "A damaged speaker cache must be ignored")

        try rig.finish()
        rig.shared.clear()
        let found = try await rig.analyze()
        #expect(rig.shared.heard == [0, 25_190, 50_380], "The recording must be heard from its start")
        let whole = try await rig.wholeFile()
        #expect(found == whole, "The damaged cache must not change the speakers")
    }

    @Test func anotherRecordingInTheSamePlaceIsHeardFromItsStart() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        try rig.record(seconds: 60)
        let follower = rig.follower()
        await follower.runOnce(noteID: rig.noteID, captureURL: rig.url)
        var other = rig.pcm
        for frame in 0..<100 { other[40 * rig.rate * 2 + frame * 2 + 1] ^= 0x10 }
        try Self.writeCAF(to: rig.url, rate: rig.rate, pcm: other.prefix(62 * rig.rate * 2), finalized: false)
        rig.shared.clear()
        await follower.runOnce(noteID: rig.noteID, captureURL: rig.url)
        #expect(rig.shared.heard == [0, 25_190])
        #expect(rig.shared.opened == ["open 0 shortReplies"])
    }

    @Test func theWorkGoesWithTheOtherLiveWork() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        try rig.record(seconds: 60)
        let follower = rig.follower()
        await follower.runOnce(noteID: rig.noteID, captureURL: rig.url)
        try rig.files.discardPrecomputeCursor(rig.noteID)
        #expect(rig.saved != nil, "it depends on the audio alone, not on the words' recognizer")
        follower.discardPrecomputedSpans(for: rig.noteID)
        #expect(rig.saved == nil)
        // A deleted note's folder is not made again.
        let gone = rig.root.appendingPathComponent("gone/work/\(RecordedSpeakers.filename)")
        #expect(throws: (any Error).self) {
            try RecordedSpeakers(windows: [], state: DiarizerState(cache: [], elapsedMs: 0, turns: [])).save(to: gone)
        }
        #expect(!FileManager.default.fileExists(atPath: rig.root.appendingPathComponent("gone").path))
    }

    // MARK: - Limits

    @Test func theDiarizerLoadsOnlyWithRoomForItselfAndTheNextWords() async throws {
        let limit = SpeakerMemory.beforeDiarizerBytes + SpeakerMemory.diarizerBytes + CohereMemory.beforeWindowBytes
        for (left, heard) in [(limit - 1, []), (limit, [0, 25_190])] as [(Int64, [Int64])] {
            let rig = try Rig()
            defer { rig.remove() }
            try rig.record(seconds: 60)
            let shared = rig.shared
            shared.afterLoad.withLock { $0 = left }
            // What it then holds must not be the reason to release it again.
            shared.onOpen.withLock { $0 = { shared.available.withLock { $0 -= SpeakerMemory.diarizerBytes } } }
            await rig.follower().runOnce(noteID: rig.noteID, captureURL: rig.url)
            #expect(rig.shared.heard == heard)
            #expect(rig.shared.opened.count == (heard.isEmpty ? 0 : 1))
            #expect(rig.shared.entries.filter { $0 == "words" }.count >= 58)
        }
    }

    @Test func aDiarizerThatTookMoreMemoryThanExpectedHearsNothing() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        try rig.record(seconds: 60)
        let shared = rig.shared
        shared.onOpen.withLock { $0 = { shared.available.withLock { $0 = SpeakerMemory.beforeDiarizerBytes - 1 } } }
        await rig.follower().runOnce(noteID: rig.noteID, captureURL: rig.url)
        #expect(shared.opened.count == 1)
        #expect(shared.heard.isEmpty)
        #expect(shared.entries.last == "closed")
    }

    @Test func aSmallPhoneAndTheSettingKeepTodaysOrder() async throws {
        for (identify, memory) in [(true, SpeechCapability.minimumPhysicalMemory - 1), (false, 8 << 30)] as [(Bool, UInt64)] {
            let rig = try Rig()
            defer { rig.remove() }
            try rig.record(seconds: 60)
            await rig.follower(identify: identify, physicalMemory: memory).runOnce(noteID: rig.noteID, captureURL: rig.url)
            #expect(rig.shared.entries.contains("words"))
            #expect(rig.shared.opened.isEmpty)
            #expect(rig.saved == nil)
        }
    }

    /// The limits of the words hold for the speakers too, and no diarizer stays in memory meanwhile. A memory warning
    /// ends here as in the app when it comes back to the screen; until then the words wait as well.
    @Test(arguments: Pause.allCases)
    func aLimitDuringAWindowReleasesTheDiarizerAndKeepsWhatItHeard(_ pause: Pause) async throws {
        let rig = try Rig()
        defer { rig.remove() }
        try rig.record(seconds: 60)
        let shared = rig.shared
        shared.onWindow.withLock { $0 = { _ in shared.paused.withLock { $0 = pause } } }
        let follower = rig.follower()
        await follower.runOnce(noteID: rig.noteID, captureURL: rig.url)
        #expect(shared.heard == [0])
        #expect(shared.entries.last == "closed")
        #expect(!rig.budget.isHeld)
        #expect(rig.saved?.windows.count == 1)

        shared.onWindow.withLock { $0 = nil }
        shared.paused.withLock { $0 = nil }
        rig.append(60..<62)
        await follower.runOnce(noteID: rig.noteID, captureURL: rig.url)
        // After a memory warning the rest of this recording's speakers wait for Stop.
        #expect(shared.heard == (pause == .memoryWarning ? [0] : [0, 25_190]))
    }

    @Test func whenMemoryRunsLowTheSpeakersGiveTheirsBackAndTheWordsGoOn() async throws {
        let rig = try Rig()
        defer { rig.remove() }
        try rig.record(seconds: 60)
        let append = rig.append, shared = rig.shared
        shared.onWindow.withLock {
            $0 = { _ in
                shared.available.withLock { $0 = SpeakerMemory.beforeDiarizerBytes - 1 }
                append(60..<63)
            }
        }
        let follower = rig.follower()
        await follower.runOnce(noteID: rig.noteID, captureURL: rig.url)
        let entries = shared.entries
        let first = try #require(entries.firstIndex(of: "hear 0"))
        #expect(entries[first + 1] == "closed")
        #expect(entries[(first + 2)...].count >= 2 && entries[(first + 2)...].allSatisfy { $0 == "words" })
        #expect(rig.saved?.windows.count == 1)

        shared.available.withLock { $0 = 2 << 30 }
        shared.onWindow.withLock { $0 = nil }
        rig.append(63..<65)
        await follower.runOnce(noteID: rig.noteID, captureURL: rig.url)
        #expect(shared.heard == [0], "not tried again in this recording")

        try rig.finish()
        let found = try await rig.analyze()
        #expect(shared.heard == [0, 25_190, 50_380])
        let whole = try await rig.wholeFile()
        #expect(found == whole)
    }
}
