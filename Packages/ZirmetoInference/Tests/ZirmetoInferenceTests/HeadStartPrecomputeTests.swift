import AVFoundation
import ZirmetoCore
import ZirmetoEngine
import ZirmetoEngineTesting
import ZirmetoNotebook
import ZirmetoWhistle
import Foundation
import Synchronization
import Testing
@testable import ZirmetoInference

/// End-to-end verification of `D-1123`:
/// - `LiveCAFReader` + `AVAudioConverter` matches `FileReader` bit-for-bit on 48 kHz mono PCM16LE `.caf`.
/// - Paired `afterStop` vs `transcribeWhileRecording` equivalence for Parakeet (+ streaming Sortformer + voice clips
///   + CAM++ voiceprint matching) and Whistle (97-tap FIR + `WhistleSpeechGate` + `WhistlePipelineState`).
/// - Negative controls: simulated `CAFRepair` truncation/alteration inside the prefix, thermal `.serious`, low memory,
///   backgrounding, `NativeBudget` preemption, and zero native model allocation in `recordOnly` / `afterStop`.
@Suite(.serialized) struct HeadStartPrecomputeTests {
    // MARK: - CAF synthesis helpers

    /// Generates 48 kHz mono PCM16LE bytes with a 1 kHz burst in each second N so both Parakeet and Whistle
    /// test recognizers produce deterministic per-second words after 48 kHz -> 16 kHz resampling.
    private static func make48kPCM16LE(seconds: Int) -> Data {
        let rate = 48_000
        let totalFrames = seconds * rate
        var data = Data(capacity: totalFrames * 2)
        for sec in 0..<seconds {
            let amp = Double(min(sec + 5, 50)) / 100.0 * 0.5
            for f in 0..<rate {
                // Speech burst in [0.25 s ..< 0.55 s) of each second, silence around it.
                let sampleDouble: Double
                if f >= rate / 4 && f < rate * 11 / 20 {
                    let phase = 2.0 * Double.pi * 1_000.0 * Double(f) / Double(rate)
                    sampleDouble = sin(phase) * amp
                } else {
                    sampleDouble = 0
                }
                var i16 = Int16(max(-32768, min(32767, Int((sampleDouble * 32768.0).rounded())))).littleEndian
                withUnsafeBytes(of: &i16) { data.append(contentsOf: $0) }
            }
        }
        return data
    }

    private static func writeCAF(to url: URL, sampleRate: Double = 48_000, pcm: Data, finalized: Bool) throws {
        var out = Data()
        out.append(contentsOf: "caff".utf8)
        out.append(contentsOf: [0, 1, 0, 0])
        out.append(contentsOf: "desc".utf8)
        appendBE(&out, Int64(32))
        appendBE(&out, sampleRate.bitPattern)
        out.append(contentsOf: "lpcm".utf8)
        appendBE(&out, UInt32(2))
        appendBE(&out, UInt32(2))
        appendBE(&out, UInt32(1))
        appendBE(&out, UInt32(1))
        appendBE(&out, UInt32(16))
        out.append(contentsOf: "data".utf8)
        appendBE(&out, finalized ? Int64(pcm.count + 4) : Int64(-1))
        appendBE(&out, UInt32(0))
        out.append(pcm)
        try out.write(to: url)
    }

    private static func appendBE<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    static func installSparseModel(_ model: ModelDescriptor, in root: URL) throws {
        let dir = model.directory(in: root)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for artifact in model.artifacts {
            let url = dir.appendingPathComponent(artifact.name)
            FileManager.default.createFile(atPath: url.path, contents: nil)
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(artifact.size))
            try handle.close()
        }
        try Data("notices".utf8).write(to: dir.appendingPathComponent(ModelDescriptor.noticeFile))
    }

    // MARK: - Cohere on a growing CAF

    static func recordingCohere(root: URL, verified: Bool = true,
                                backend: @escaping @Sendable () -> String = { "cpu" },
                                onLoad: @escaping @Sendable () -> Void = {},
                                onDecode: @escaping @Sendable ([Float]) throws -> Void = { _ in }) throws -> CohereTranscriber {
        let verifier = ModelVerifier { _, _, _ in String(repeating: "0", count: 64) }
        for model in [ModelCatalog.cohereNano, ModelCatalog.vad] {
            try installSparseModel(model, in: root)
            if verified { verifier.markVerified(model, in: root) }
        }
        let runtime = CohereSpeechRuntime(makeDecoder: { config in
            onLoad()
            return CohereTranscriberTests.FakeCohereDecoder(config: config, backend: backend()) { slice in
                try onDecode(slice)
                let greeting = slice.contains { $0 > 0.038 } ? "Buonasera" : "Buongiorno"
                let words = [greeting, "a", "tutti", "oggi", "parliamo."]
                return CohereRecognizedWords(text: words.joined(separator: " "), words: words.enumerated().map {
                    let start = Int64($0.offset) * 100 + 50
                    return CohereRawWord(text: $0.element, startMs: start, endMs: start + 80)
                })
            }
        }, makeDetector: { _ in CohereTranscriberTests.FakeDetector() })
        return CohereTranscriber(models: .init(root: root, verifier: verifier), runtime: runtime,
                                 vadFactory: { _ in { $0.contains(where: { abs($0) > 0.01 }) ? 0.95 : 0.01 } },
                                 availableMemory: { 2 << 30 }, physicalCores: { 4 })
    }

    private enum Interruption: Equatable, Sendable { case stop, firstPhrase, stopThenPreempt, suspendThenStop, warning }

    private func cohereLane(prefix: Data?, final: Data, switchFromWhistle: Bool = false,
                            liveBackend: String = "cpu", finalBackend: String = "cpu",
                            interruption: Interruption? = nil) async throws
        -> (note: Note, live: [DraftWord], calls: [String]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NoteStore(root: root.appendingPathComponent("notes"))
        var note = Note(title: "Cohere", audioFilename: "capture.caf")
        note.duration = Double(final.count) / 96_000
        try await store.save(note)
        let url = store.audioURL(for: note)
        let files = CheckpointFiles(notes: store)
        let budget = NativeBudget()
        let calls = Mutex<[String]>([])
        let live = Mutex<[DraftWord]>([])
        let backend = Mutex(liveBackend)
        let warning = Mutex(false)
        let entered = LiveTranscriptionGuardTests.EventGate()
        let release = DispatchSemaphore(value: 0)
        let stopAfter = interruption == .firstPhrase ? 1 : 3
        let remaining = Mutex(stopAfter)
        let transcriber = try Self.recordingCohere(root: root, backend: { backend.withLock { $0 } }, onDecode: { pcm in
            calls.withLock { $0.append(CohereFinal.pcmSHA256(pcm)) }
            if interruption != nil, remaining.withLock({ $0 -= 1; return $0 == 0 }) {
                entered.signal()
                release.wait()
            }
        })
        if let prefix {
            try Self.writeCAF(to: url, pcm: prefix, finalized: false)
            let useCohere = Mutex(!switchFromWhistle)
            let whistle = CAFPrefixPrecomputer.WhistleEngine(
                acceptance: { WhistleCapability(arm64: true, operatingSystemSupported: true, cpuSupported: true,
                                                bundleVerified: true, pipelineAccepted: true, deviceAccepted: true) },
                backend: Self.deterministicWhistleBackend(), skipBundleVerification: true)
            let follower = CAFPrefixPrecomputer(
                checkpoints: files, budget: budget, mode: { .transcribeWhileRecording },
                engine: { useCohere.withLock { $0 } ? .cohere(transcriber) : .whistle(whistle) },
                pressure: .init(thermalState: { .nominal }, availableMemory: { 2 << 30 }, isLowPowerModeEnabled: { false },
                                physicalMemory: { 4 << 30 }, isMemoryWarningActive: { warning.withLock { $0 } }),
                onLiveWords: { _, words, _ in live.withLock { $0 = words } }
            )
            if let interruption {
                follower.start(noteID: note.id, captureURL: url)
                await entered.wait()
                let before = live.withLock { $0 }
                if interruption == .warning { warning.withLock { $0 = true } }
                if interruption == .suspendThenStop { follower.suspend() }
                let stop = follower.cancelCurrent(noteID: note.id)
                if interruption == .stopThenPreempt { _ = follower.cancelCurrent() }
                release.signal()
                await stop?.value
                #expect(stop != nil)
                #expect(!budget.isHeld)
                #expect(calls.withLock { $0.count } == stopAfter)
                #expect(live.withLock { $0 } == before)
                let cache = try #require(files.cohereCacheURL(for: note.id))
                #expect(CohereDiskRawCache.hasData(at: cache) == (stopAfter > 1))
            } else {
                if switchFromWhistle {
                    await follower.runOnce(noteID: note.id, captureURL: url)
                    try #require(follower.hasPrecomputeCheckpoint(for: note.id))
                    useCohere.withLock { $0 = true }
                    #expect(!follower.hasPrecomputeCheckpoint(for: note.id))
                }
                await follower.runOnce(noteID: note.id, captureURL: url)
                #expect(follower.hasPrecomputeCheckpoint(for: note.id))
                if !switchFromWhistle {
                    #expect(try files.load(note.id) == nil)
                    useCohere.withLock { $0 = false }
                    #expect(!follower.hasPrecomputeCheckpoint(for: note.id))
                    useCohere.withLock { $0 = true }
                }
                #expect(!budget.isHeld)
                #expect(calls.withLock { $0.count } == 5)
                // A pause/resume on the same writer cannot flush or re-decode the last open phrase.
                await follower.runOnce(noteID: note.id, captureURL: url)
                #expect(calls.withLock { $0.count } == 5)
                await follower.stop(noteID: note.id)
            }
        }
        calls.withLock { $0.removeAll() }
        backend.withLock { $0 = finalBackend }
        try Self.writeCAF(to: url, pcm: final, finalized: true)
        let analyzer = DeterministicSpeakerAnalyzer(engines: DeterministicSpeakerEngines(), turns: [
            SpeakerTurn(speakerID: "one", start: 0, end: 1.5),
            SpeakerTurn(speakerID: "two", start: 1.5, end: 6)
        ])
        let provenance = ProvenanceFiles(notes: store)
        let runner = TranscriptionJob(
            notes: store, transcriber: transcriber, analyzer: analyzer, checkpoints: files,
            provenance: provenance, host: TestJobHost(store: store, identifySpeakers: true) { _ in },
            clock: SystemClock(), budget: budget, availableMemory: { 2 << 30 }
        )
        let job = Job(noteID: note.id, seq: 1, kind: .transcribe, state: .running, language: "", enqueuedAt: Date(),
                      recognizer: SpeechRecognizer.cohereNano.rawValue)
        let outcome = await runner.run(job, stop: StopSignal()) { _ in }
        #expect(outcome == .done)
        #expect(!FileManager.default.fileExists(atPath: files.directory(for: note.id).path))
        let saved = try #require(await store.note(note.id))
        let exported = try #require(provenance.provenance(for: saved))
        #expect(exported.model == ModelCatalog.cohereNanoProvenanceModel)
        #expect(exported.language == saved.language)
        #expect(exported.recognitionProfile == CohereFinalProfile.default.rawValue)
        #expect(exported.speakerDiarization?.speakerCount == 2)
        #expect(exported.speakerDiarization?.turnCount == 2)
        return (saved, live.withLock { $0 }, calls.withLock { $0 })
    }

    @MainActor @Test(.timeLimit(.minutes(1)))
    func continueTakesTheLiveBudgetThroughSpeakerAnalysisAndReturnsItBeforeStop() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "zirmeto.live-priority.\(UUID())"
        defer {
            try? FileManager.default.removeItem(at: root)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let notes = try NoteStore(root: root.appendingPathComponent("notes"))
        try await notes.load()
        let jobs = JobStore(repository: JobRepository(root: root))
        let clock = FakeClock()
        let settings = SettingsStore(defaults: UserDefaults(suiteName: suite)!, clock: clock, defaultLanguage: "en")
        let liveID = UUID(), liveURL = root.appendingPathComponent("live.caf")
        let budget = NativeBudget(), blocked = Mutex(false), starts = Mutex(0)
        let ready = LiveTranscriptionGuardTests.EventGate(), parked = LiveTranscriptionGuardTests.EventGate()
        let resumed = LiveTranscriptionGuardTests.EventGate(), speakers = Mutex(false)
        let transcriber = try Self.recordingCohere(root: root)
        let pre = CAFPrefixPrecomputer(
            checkpoints: CheckpointFiles(noteDirectory: { _ in root }), budget: budget,
            mode: { .transcribeWhileRecording }, engine: { .cohere(transcriber) },
            pressure: .init(thermalState: { .nominal }, availableMemory: { 2 << 30 },
                            hasForegroundSavedJob: { blocked.withLock { $0 } }, isLowPowerModeEnabled: { false }),
            pollInterval: .seconds(60), onLiveWords: { _, _, _ in ready.signal() },
            onPressureStateChanged: { _, reason in if reason == .foregroundJob { parked.signal() } },
            onBeginAudioWork: {
                if starts.withLock({ $0 += 1; return $0 }) > 1 { resumed.signal() }
            }
        )
        // Cohere's whole-file speaker pass checks model status after the word
        // decoder released its budget and before acquiring it for analysis.
        let analyzer = DeterministicSpeakerAnalyzer(engines: DeterministicSpeakerEngines(), beforeAnalysis: {
            #expect(!budget.isHeld)
            #expect(blocked.withLock { $0 })
            pre.start(noteID: liveID, captureURL: liveURL)
            await parked.wait()
            #expect(!budget.isHeld)
            #expect(starts.withLock { $0 } == 1)
        })
        let runner = TranscriptionJob(
            notes: notes, transcriber: transcriber, analyzer: analyzer, checkpoints: CheckpointFiles(notes: notes),
            provenance: ProvenanceFiles(notes: notes), host: TestJobHost(store: notes, identifySpeakers: true) { _ in
                #expect(blocked.withLock { $0 })
                speakers.withLock { $0 = true }
            }, clock: clock, budget: budget, availableMemory: { 2 << 30 })
        let coordinator = TranscriptionCoordinator(.init(
            jobs: jobs, notes: notes, runner: runner, checkpoints: NoteWorkFolders(notes: notes),
            consent: ModelConsent { _, _ in true }, notifier: FakeNotifier(), background: FakeBackgroundRunner(),
            clock: clock, recognizer: SpeechRecognizer.cohereNano.rawValue,
            onPreemptPrecompute: { await pre.preempt() }), settings: settings)
        coordinator.onRecordingWorkBlocked = { active in
            blocked.withLock { $0 = active }
            pre.wake()
        }
        try await coordinator.reconcileOnStart()
        var saved = Note(title: "Saved", audioFilename: "capture.caf")
        saved.duration = 6
        try await notes.save(saved)
        try Self.writeCAF(to: notes.audioURL(for: saved), pcm: Self.make48kPCM16LE(seconds: 6), finalized: true)
        settings.queueHold = .user
        try await jobs.enqueue(saved.id, kind: .transcribe, language: "", now: clock.now,
                               recognizer: SpeechRecognizer.cohereNano.rawValue)
        try Self.writeCAF(to: liveURL, pcm: Self.make48kPCM16LE(seconds: 3), finalized: false)
        pre.start(noteID: liveID, captureURL: liveURL)
        await ready.wait()
        #expect(budget.isHeld)
        coordinator.continueQueue()
        await coordinator.awaitIdle()
        #expect(await jobs.all().isEmpty)
        #expect(speakers.withLock { $0 })
        #expect(!blocked.withLock { $0 })
        await resumed.wait()
        #expect(budget.isHeld)
        await pre.stop(noteID: liveID)
        #expect(!budget.isHeld)
    }

    private func normalized(_ note: Note) -> [DraftWord] {
        note.transcript.flatMap(\.draftWords).map {
            var word = $0
            word.speaker = String($0.speaker.split(separator: "_").last ?? "")
            return word
        }
    }

    @Test func metalAndItsCPUFallbackCannotReuseEachOthersSpans() async throws {
        // The Metal preference is the same in every run. Only the backend
        // that actually loaded changes, just as on native fallback.
        let pcm = Self.make48kPCM16LE(seconds: 6)
        let cold = try await cohereLane(prefix: nil, final: pcm)
        for (live, final) in [("mtl0", "cpu"), ("cpu", "mtl0"), ("mtl0", "mtl0")] {
            let warm = try await cohereLane(prefix: pcm, final: pcm, liveBackend: live, finalBackend: final)
            #expect(warm.calls.count == (live == final ? 1 : 6))
            #expect(normalized(warm.note) == normalized(cold.note))
        }
    }

    @Test func switchingFromWhistleMustKeepTheNewCohereHitsThroughStop() async throws {
        let pcm = Self.make48kPCM16LE(seconds: 6)
        let warm = try await cohereLane(prefix: pcm, final: pcm, switchFromWhistle: true)
        let cold = try await cohereLane(prefix: nil, final: pcm)
        #expect(warm.calls == Array(cold.calls.suffix(1)))
        #expect(normalized(warm.note) == normalized(cold.note))
    }

    @Test func stopDuringACoherePhraseCanReuseItsResultWithoutPublishingLateWords() async throws {
        let audio = Self.make48kPCM16LE(seconds: 6)
        let cold = try await cohereLane(prefix: nil, final: audio)
        #expect(cold.calls.count == 6)
        let scenarios: [(Interruption, Int)] = [
            (.stop, 3), (.firstPhrase, 0), (.stopThenPreempt, 2), (.suspendThenStop, 2), (.warning, 2)
        ]
        for (interruption, hits) in scenarios {
            let saved = try await cohereLane(prefix: audio, final: audio, interruption: interruption)
            #expect(saved.calls == Array(cold.calls.dropFirst(hits)))
            #expect(saved.live.count == (interruption == .firstPhrase ? 0 : 10))
            #expect(normalized(saved.note) == normalized(cold.note))
            #expect(saved.note.language == cold.note.language)
        }
    }

    @Test func thePhraseFinishedAtStopStillRequiresTheSameSamples() async throws {
        let audio = Self.make48kPCM16LE(seconds: 6)
        let replacement = Self.make48kPCM16LE(seconds: 7).suffix(96_000)
        let repaired = Data(audio.prefix(2 * 96_000)) + Data(replacement) + Data(audio.suffix(3 * 96_000))
        let cold = try await cohereLane(prefix: nil, final: repaired)
        let saved = try await cohereLane(prefix: audio, final: repaired, interruption: .stop)
        let changed = try #require(cold.calls.dropFirst(2).first)
        #expect(saved.calls.contains(changed))
        #expect(normalized(saved.note) == normalized(cold.note))
        #expect(saved.note.language == cold.note.language)
    }

    @Test func cohereReplaysClosedSpansOnStopAndChecksRepairedAudioByContent() async throws {
        let original = Self.make48kPCM16LE(seconds: 6)
        let changedFirst = Self.make48kPCM16LE(seconds: 7).suffix(96_000)
        let repaired = Data(changedFirst) + original[96_000..<(3 * 96_000)]
        for final in [original, repaired] {
            let cold = try await cohereLane(prefix: nil, final: final)
            let warm = try await cohereLane(prefix: original, final: final)
            #expect(warm.live.count == 25)
            #expect(warm.live.allSatisfy { $0.speaker.isEmpty })
            #expect(warm.calls.count < cold.calls.count)
            if final == original {
                #expect(cold.calls.count == 6)
                #expect(warm.calls == Array(cold.calls.suffix(1)))
            } else {
                #expect(warm.calls.first == cold.calls.first)
                #expect(warm.note.transcript.flatMap(\.draftWords).first?.text == "Buonasera")
            }
            #expect(normalized(warm.note) == normalized(cold.note))
            #expect(Set(normalized(warm.note).map(\.speaker)) == ["one", "two"])
            #expect(warm.note.language == cold.note.language)
            #expect(warm.note.language == "it")
            #expect(warm.note.recordingDetails?.writingDown?.recognitionProfile == CohereFinalProfile.default.rawValue)
            #expect(warm.note.recordingDetails?.writingDown?.recognitionProfile == cold.note.recordingDetails?.writingDown?.recognitionProfile)
        }
    }

    // MARK: - 1. LiveCAFReader + AVAudioConverter matches FileReader bit-for-bit

    @Test func liveCAFReaderConverterMatchesFileReaderBitForBit() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("capture.caf")
        let pcm = Self.make48kPCM16LE(seconds: 5)
        try Self.writeCAF(to: url, pcm: pcm, finalized: true)

        let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let fileReader = try FileReader(url: url, from: 0, to: outputFormat, downmix: true)
        var fileSamples: [Float] = []
        while let (buf, _) = fileReader.nextBuffer() {
            let count = Int(buf.frameLength)
            fileSamples.append(contentsOf: UnsafeBufferPointer(start: buf.floatChannelData![0], count: count))
        }

        let liveReader = try LiveCAFReader(url: url)
        defer { liveReader.close() }
        let sourceFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        let converter = try #require(AVAudioConverter(from: sourceFormat, to: outputFormat))
        converter.downmix = true

        var liveSamples: [Float] = []
        for sec in 0..<4 {
            let floats = try liveReader.readFloats(fromFrame: UInt64(sec * 48_000), frameCount: 48_000)
            let block = try #require(AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: 48_000))
            block.frameLength = 48_000
            floats.withUnsafeBufferPointer { block.floatChannelData![0].update(from: $0.baseAddress!, count: 48_000) }
            let cap = AVAudioFrameCount((48_000.0 * (16_000.0 / 48_000.0)).rounded(.up)) + 32
            let out = try #require(AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: cap))
            var consumed = false
            var err: NSError?
            let status = converter.convert(to: out, error: &err) { _, st in
                if consumed { st.pointee = .noDataNow; return nil }
                consumed = true
                st.pointee = .haveData
                return block
            }
            #expect(status != .error && err == nil)
            liveSamples.append(contentsOf: UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength)))
        }

        #expect(liveSamples.count > 0)
        #expect(liveSamples == Array(fileSamples.prefix(liveSamples.count)),
                "LiveCAFReader + AVAudioConverter must match FileReader bit-for-bit over committed blocks")
    }

    // MARK: - 2. Paired afterStop vs transcribeWhileRecording (Parakeet + Sortformer + CAM++)

    @Test func pairedAfterStopVsTranscribeWhileRecordingParakeetWithSpeakersAndVoiceprints() async throws {
        let fullPCM = Self.make48kPCM16LE(seconds: 65)
        let prefixPCM = fullPCM.prefix(35 * 48_000 * 2) // 35 s recorded so far (> 28 s first window)

        let baseline = try await runParakeetLane(fullPCM: fullPCM, growingPrefixPCM: nil)
        let headStart = try await runParakeetLane(fullPCM: fullPCM, growingPrefixPCM: prefixPCM)

        #expect(headStart.precomputeCheckpointsSaved >= 1, "transcribeWhileRecording must write a precompute checkpoint")
        #expect(headStart.postStopDecodeCalls < baseline.postStopDecodeCalls,
                "post-Stop Parakeet must skip already-precomputed windows")

        // Assert identical final words, timestamps, speaker turns (normalized slot order), voiceprint matches, and provenance.
        let baseWords = baseline.note.transcript.flatMap(\.draftWords)
        let headWords = headStart.note.transcript.flatMap(\.draftWords)
        #expect(!baseWords.isEmpty)
        #expect(headWords.map(\.text) == baseWords.map(\.text))
        #expect(headWords.map(\.startMs) == baseWords.map(\.startMs))
        #expect(headWords.map(\.endMs) == baseWords.map(\.endMs))

        // Normalize per-run speaker UUID prefix to slot suffix so speaker assignments match identically.
        let slotOf: (String) -> String = { id in id.split(separator: "_").last.map(String.init) ?? id }
        #expect(headWords.map { slotOf($0.speaker) } == baseWords.map { slotOf($0.speaker) })

        #expect(headStart.appliedPrints.count == baseline.appliedPrints.count)
        #expect(!headStart.appliedPrints.isEmpty)
        for (a, b) in zip(headStart.appliedPrints, baseline.appliedPrints) {
            #expect(a.vector == b.vector)
            #expect(a.speechSeconds == b.speechSeconds)
        }

        let baseProv = try #require(baseline.provenance)
        let headProv = try #require(headStart.provenance)
        #expect(headProv.engine == baseProv.engine)
        #expect(headProv.model == baseProv.model)
        #expect(headProv.segmentation == baseProv.segmentation)
        #expect(headProv.language == baseProv.language)
        #expect(headProv.resumedFromMs == baseProv.resumedFromMs)
        // Comparing two absent records would let a missing speaker handoff pass.
        let diarization = try #require(baseProv.speakerDiarization)
        #expect(diarization.speakerCount > 0 && diarization.turnCount > 0)
        #expect(baseProv.speakerIdentification != nil)
        #expect(headProv.speakerDiarization?.speakerCount == baseProv.speakerDiarization?.speakerCount)
        #expect(headProv.speakerDiarization?.turnCount == baseProv.speakerDiarization?.turnCount)
        #expect(headProv.speakerIdentification?.speakersWithPrints == baseProv.speakerIdentification?.speakersWithPrints)
    }

    // MARK: - 3. Paired afterStop vs transcribeWhileRecording (Whistle)

    @Test func pairedAfterStopVsTranscribeWhileRecordingWhistle() async throws {
        let fullPCM = Self.make48kPCM16LE(seconds: 12)
        let prefixPCM = fullPCM.prefix(7 * 48_000 * 2) // 7 s committed during recording

        let baseline = try await runWhistleLane(fullPCM: fullPCM, growingPrefixPCM: nil)
        let headStart = try await runWhistleLane(fullPCM: fullPCM, growingPrefixPCM: prefixPCM)

        #expect(headStart.precomputeCheckpointsSaved >= 1)
        #expect(headStart.postStopEarliestFrameRead > 0, "post-Stop Whistle must seek past precomputed sourceFrame")

        let baseWords = baseline.note.transcript.flatMap(\.draftWords)
        let headWords = headStart.note.transcript.flatMap(\.draftWords)
        #expect(!baseWords.isEmpty)
        #expect(headWords.map(\.text) == baseWords.map(\.text))
        #expect(headWords.map(\.startMs) == baseWords.map(\.startMs))
        #expect(headWords.map(\.endMs) == baseWords.map(\.endMs))
        #expect(headStart.note.language == baseline.note.language)

        let baseProv = try #require(baseline.provenance)
        let headProv = try #require(headStart.provenance)
        #expect(headProv.engine == baseProv.engine)
        #expect(headProv.model == baseProv.model)
        #expect(headProv.segmentation == baseProv.segmentation)
        #expect(headProv.language == baseProv.language)
        #expect(headProv.resumedFromMs == baseProv.resumedFromMs)
    }

    @Test func whistleSegmentEndClampAppliesInBothPostStopAndHeadStartPaths() async throws {
        // Decoder emits a word ending 60 ms past the segment duration (within WhistleResult.parse's 80 ms overrun).
        // Both WhistleTranscriber (post-Stop) and CAFPrefixPrecomputer (head-start) must clamp word.end to segment.end.
        let fullPCM = Self.make48kPCM16LE(seconds: 12)
        let prefixPCM = fullPCM.prefix(7 * 48_000 * 2)

        let baseline = try await runWhistleLane(fullPCM: fullPCM, growingPrefixPCM: nil, wordEndOverrunSeconds: 0.06)
        let headStart = try await runWhistleLane(fullPCM: fullPCM, growingPrefixPCM: prefixPCM, wordEndOverrunSeconds: 0.06)

        #expect(baseline.outcome == .done)
        #expect(headStart.outcome == .done)
        #expect(headStart.precomputeCheckpointsSaved >= 1)
        #expect(headStart.postStopEarliestFrameRead > 0)
        #expect(!baseline.note.transcript.isEmpty)
        let baseWords = baseline.note.transcript.flatMap(\.draftWords)
        let headWords = headStart.note.transcript.flatMap(\.draftWords)
        #expect(headWords.map(\.text) == baseWords.map(\.text))
        #expect(headWords.map(\.startMs) == baseWords.map(\.startMs))
        #expect(headWords.map(\.endMs) == baseWords.map(\.endMs))

        var sawClampedEnd = false
        for transcript in [baseline.note.transcript, headStart.note.transcript] {
            for segment in transcript {
                for word in segment.words {
                    #expect(word.start >= segment.start - 1e-6)
                    #expect(word.end >= word.start - 1e-6)
                    #expect(word.end <= segment.end + 1e-6, "Whistle word end \(word.end) exceeded segment end \(segment.end)")
                    if abs(word.end - segment.end) < 1e-6 {
                        sawClampedEnd = true
                    }
                }
            }
        }
        #expect(sawClampedEnd, "Expected at least one word end clamped to segment.end")
    }

    @Test func whistlePrecomputeThrottlesPeriodicDiskWritesToTenSecondsAndFlushesOnExit() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try NoteStore(root: dir.appendingPathComponent("notes", isDirectory: true))
        let checkpoints = CheckpointFiles(notes: store)
        let capability = WhistleCapability(arm64: true, operatingSystemSupported: true, cpuSupported: true,
                                           bundleVerified: true, pipelineAccepted: true, deviceAccepted: true)

        // Case A: 25 s growing CAF (24 full 1 s blocks behind 0.1 s safety margin) ->
        // periodic saves at 10 s and 20 s plus final flush at 24 s (3 writes instead of 24).
        do {
            let note = Note(title: "WhistleThrottle25s", audioFilename: "capture.caf")
            try await store.save(note)
            let cafURL = store.audioURL(for: note)
            try Self.writeCAF(to: cafURL, pcm: Self.make48kPCM16LE(seconds: 25), finalized: false)

            let savedFrames = Mutex<[Int64]>([])
            let pre = CAFPrefixPrecomputer(
                checkpoints: checkpoints,
                budget: NativeBudget(),
                mode: { .transcribeWhileRecording },
                engine: { .whistle(.init(acceptance: { capability }, backend: Self.deterministicWhistleBackend(), skipBundleVerification: true)) },
                pressure: PrecomputePressure(isAppActive: { true }, thermalState: { .nominal }, availableMemory: { 2 << 30 }),
                safetyMarginFrames: 4_800,
                onCheckpointSaved: { _, cp in
                    if let frame = cp.whistle?.sourceFrame {
                        savedFrames.withLock { $0.append(frame) }
                    }
                }
            )
            await pre.runOnce(noteID: note.id, captureURL: cafURL)

            let actualFrames: [Int64] = savedFrames.withLock { $0 }
            let expectedFrames: [Int64] = [480_000, 960_000, 1_152_000]
            #expect(actualFrames == expectedFrames,
                    "Whistle precompute must persist at 10 s intervals and flush settled tail on exit")
            let loaded = try #require(try checkpoints.load(note.id))
            let expectedFinalFrame: Int64 = 1_152_000
            #expect(loaded.whistle?.sourceFrame == expectedFinalFrame)
        }

        // Case B: 21 s growing CAF (20 full 1 s blocks, exact multiple of 10 s) ->
        // periodic saves at 10 s and 20 s only, no duplicate flush at exit.
        do {
            let note = Note(title: "WhistleThrottle21s", audioFilename: "capture.caf")
            try await store.save(note)
            let cafURL = store.audioURL(for: note)
            try Self.writeCAF(to: cafURL, pcm: Self.make48kPCM16LE(seconds: 21), finalized: false)

            let savedFrames = Mutex<[Int64]>([])
            let pre = CAFPrefixPrecomputer(
                checkpoints: checkpoints,
                budget: NativeBudget(),
                mode: { .transcribeWhileRecording },
                engine: { .whistle(.init(acceptance: { capability }, backend: Self.deterministicWhistleBackend(), skipBundleVerification: true)) },
                pressure: PrecomputePressure(isAppActive: { true }, thermalState: { .nominal }, availableMemory: { 2 << 30 }),
                safetyMarginFrames: 4_800,
                onCheckpointSaved: { _, cp in
                    if let frame = cp.whistle?.sourceFrame {
                        savedFrames.withLock { $0.append(frame) }
                    }
                }
            )
            await pre.runOnce(noteID: note.id, captureURL: cafURL)

            let actualFrames: [Int64] = savedFrames.withLock { $0 }
            let expectedFrames: [Int64] = [480_000, 960_000]
            #expect(actualFrames == expectedFrames,
                    "Exact 10 s multiple must not double-write on exit")
        }
    }

    @Test func whistlePrecomputeFlushesUncommittedWorkImmediatelyOnYieldAndStop() async throws {
        final class CancellationGate: @unchecked Sendable {
            private let lock = Mutex<(continuation: CheckedContinuation<Void, Never>?, resumed: Bool)>((nil, false))

            func waitUntilCancelled() async {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { cont in
                        let shouldResumeNow = lock.withLock { state -> Bool in
                            if state.resumed { return true }
                            state.continuation = cont
                            return false
                        }
                        if shouldResumeNow { cont.resume() }
                    }
                } onCancel: {
                    let cont = lock.withLock { state -> CheckedContinuation<Void, Never>? in
                        state.resumed = true
                        let pending = state.continuation
                        state.continuation = nil
                        return pending
                    }
                    cont?.resume()
                }
            }
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try NoteStore(root: dir.appendingPathComponent("notes", isDirectory: true))
        let checkpoints = CheckpointFiles(notes: store)
        let capability = WhistleCapability(arm64: true, operatingSystemSupported: true, cpuSupported: true,
                                           bundleVerified: true, pipelineAccepted: true, deviceAccepted: true)

        // Part A: Thermal yield (.serious) after 10 s periodic checkpoint + 2 more settled segments ->
        // flushes the intermediate settled state immediately before exiting.
        do {
            let note = Note(title: "WhistleYieldFlush", audioFilename: "capture.caf")
            try await store.save(note)
            let cafURL = store.audioURL(for: note)
            try Self.writeCAF(to: cafURL, pcm: Self.make48kPCM16LE(seconds: 25), finalized: false)

            let savedFrames = Mutex<[Int64]>([])
            let thermal = Mutex(ProcessInfo.ThermalState.nominal)
            let postTenSegments = Mutex(0)
            let baseBackend = Self.deterministicWhistleBackend()
            let backend = WhistleSessionBackend(
                makeVAD: baseBackend.makeVAD,
                prepare: baseBackend.prepare,
                transcribe: { samples, cap, bundle, submitted, resultReady in
                    let res = try await baseBackend.transcribe(samples, cap, bundle, submitted, resultReady)
                    if !savedFrames.withLock({ $0.isEmpty }) {
                        let count = postTenSegments.withLock { $0 += 1; return $0 }
                        if count == 2 {
                            thermal.withLock { $0 = .serious }
                        }
                    }
                    return res
                },
                close: baseBackend.close
            )

            let pre = CAFPrefixPrecomputer(
                checkpoints: checkpoints,
                budget: NativeBudget(),
                mode: { .transcribeWhileRecording },
                engine: { .whistle(.init(acceptance: { capability }, backend: backend, skipBundleVerification: true)) },
                pressure: PrecomputePressure(
                    isAppActive: { true },
                    thermalState: { thermal.withLock { $0 } },
                    availableMemory: { 2 << 30 }
                ),
                safetyMarginFrames: 4_800,
                onCheckpointSaved: { _, cp in
                    if let frame = cp.whistle?.sourceFrame {
                        savedFrames.withLock { $0.append(frame) }
                    }
                }
            )
            await pre.runOnce(noteID: note.id, captureURL: cafURL)

            let frames: [Int64] = savedFrames.withLock { $0 }
            let tenSecondsFrames: Int64 = 480_000
            let twentySecondsFrames: Int64 = 960_000
            #expect(frames.count == 2, "Expected 10 s periodic checkpoint plus immediate flush on thermal yield")
            #expect(frames.first == tenSecondsFrames)
            let flushedFrame: Int64 = try #require(frames.last)
            #expect(flushedFrame > tenSecondsFrames)
            #expect(flushedFrame < twentySecondsFrames)
            let persistedFrame: Int64? = try checkpoints.load(note.id)?.whistle?.sourceFrame
            #expect(persistedFrame == flushedFrame)
        }

        // Part B: Stop (`precomputer.stop(noteID:)`) in continuous mode after 10 s periodic checkpoint ->
        // flushes settled work even though the follower task is cancelled.
        do {
            let note = Note(title: "WhistleStopFlush", audioFilename: "capture.caf")
            try await store.save(note)
            let cafURL = store.audioURL(for: note)
            try Self.writeCAF(to: cafURL, pcm: Self.make48kPCM16LE(seconds: 25), finalized: false)

            let savedFrames = Mutex<[Int64]>([])
            let (enteredPostTen, enteredPostTenCont) = AsyncStream.makeStream(of: Void.self)
            let pausedOnce = Mutex(false)
            let gate = CancellationGate()
            let baseBackend = Self.deterministicWhistleBackend()
            let backend = WhistleSessionBackend(
                makeVAD: baseBackend.makeVAD,
                prepare: baseBackend.prepare,
                transcribe: { samples, cap, bundle, submitted, resultReady in
                    let res = try await baseBackend.transcribe(samples, cap, bundle, submitted, resultReady)
                    if !savedFrames.withLock({ $0.isEmpty }) {
                        let shouldPause = pausedOnce.withLock { already -> Bool in
                            if already { return false }
                            already = true
                            return true
                        }
                        if shouldPause {
                            enteredPostTenCont.yield()
                            enteredPostTenCont.finish()
                            await gate.waitUntilCancelled()
                        }
                    }
                    return res
                },
                close: baseBackend.close
            )

            let pre = CAFPrefixPrecomputer(
                checkpoints: checkpoints,
                budget: NativeBudget(),
                mode: { .transcribeWhileRecording },
                engine: { .whistle(.init(acceptance: { capability }, backend: backend, skipBundleVerification: true)) },
                pressure: PrecomputePressure(isAppActive: { true }, thermalState: { .nominal }, availableMemory: { 2 << 30 }),
                safetyMarginFrames: 4_800,
                onCheckpointSaved: { _, cp in
                    if let frame = cp.whistle?.sourceFrame {
                        savedFrames.withLock { $0.append(frame) }
                    }
                }
            )
            pre.start(noteID: note.id, captureURL: cafURL)
            for await _ in enteredPostTen { break }
            await pre.stop(noteID: note.id)

            let frames: [Int64] = savedFrames.withLock { $0 }
            let tenSecondsFrames: Int64 = 480_000
            let twentySecondsFrames: Int64 = 960_000
            #expect(frames.count == 2, "Expected 10 s periodic checkpoint plus immediate flush on Stop")
            #expect(frames.first == tenSecondsFrames)
            let flushedFrame: Int64 = try #require(frames.last)
            #expect(flushedFrame > tenSecondsFrames)
            #expect(flushedFrame < twentySecondsFrames)
            let persistedFrame: Int64? = try checkpoints.load(note.id)?.whistle?.sourceFrame
            #expect(persistedFrame == flushedFrame)
        }
    }

    // MARK: - 4. Negative controls

    @Test func cafRepairTruncationOrAlterationInsidePrefixFallsBackToCleanFullDecode() async throws {
        let fullPCM = Self.make48kPCM16LE(seconds: 12)
        let prefixPCM = fullPCM.prefix(7 * 48_000 * 2)

        // Case A: Simulated CAFRepair truncation inside the committed prefix (final file shorter than committedUnitCount).
        let truncatedPCM = fullPCM.prefix(4 * 48_000 * 2)
        let truncatedRun = try await runWhistleLane(fullPCM: truncatedPCM, growingPrefixPCM: prefixPCM)
        #expect(truncatedRun.precomputeCheckpointsSaved >= 1)
        #expect(truncatedRun.outcome == .done, "Truncation inside prefix must discard precompute and succeed, never CHECKPOINT_MISMATCH")
        #expect(truncatedRun.postStopEarliestFrameRead == 0, "Fallback must decode cleanly from frame 0")

        // Case B: Simulated CAFRepair byte alteration inside the committed prefix.
        var alteredPCM = fullPCM
        alteredPCM[100] ^= 0xFF
        let alteredRun = try await runWhistleLane(fullPCM: alteredPCM, growingPrefixPCM: prefixPCM)
        #expect(alteredRun.precomputeCheckpointsSaved >= 1)
        #expect(alteredRun.outcome == .done, "Alteration inside prefix must discard precompute and succeed, never CHECKPOINT_MISMATCH")
        #expect(alteredRun.postStopEarliestFrameRead == 0, "Fallback must decode cleanly from frame 0")
    }

    @Test func malformedPrecomputeCheckpointsDiscardAndDecodeCleanlyThroughJob() async throws {
        let fullPCM = Self.make48kPCM16LE(seconds: 6)

        // Case A: Unsupported version in precompute checkpoint with no backup -> discard & clean decode.
        let unsupported = try await runWhistleJobWithRawCheckpoint(
            fullPCM: fullPCM,
            mainJSON: #"{"version":99,"origin":"precompute","source":"capture.caf"}"#,
            backupJSON: nil
        )
        #expect(unsupported.outcome == .done)
        #expect(unsupported.earliestFrameRead == 0)
        #expect(!unsupported.note.transcript.isEmpty)

        // Case B: Malformed typed field in precompute checkpoint with corrupt backup -> discard & clean decode.
        let malformed = try await runWhistleJobWithRawCheckpoint(
            fullPCM: fullPCM,
            mainJSON: #"{"version":1,"origin":"precompute","source":"capture.caf","signature":"1:2","model":"m","segments":[],"doneMs":"bad","totalMs":0,"elapsedMs":0,"inferenceMs":0,"resumedFromMs":0,"wordsComplete":false}"#,
            backupJSON: "{corrupt"
        )
        #expect(malformed.outcome == .done)
        #expect(malformed.earliestFrameRead == 0)
        #expect(!malformed.note.transcript.isEmpty)

        // Case C: Non-precompute (batch) unsupported version with no backup -> still fails with CHECKPOINT_MISMATCH.
        let batchMismatch = try await runWhistleJobWithRawCheckpoint(
            fullPCM: fullPCM,
            mainJSON: #"{"version":99,"source":"capture.caf"}"#,
            backupJSON: nil
        )
        #expect(batchMismatch.outcome == .failed(.checkpointMismatch))
    }

    @Test func deletedOrTruncatedClipsSidecarDiscardsPrecomputeAndPreservesVoiceprints() async throws {
        let fullPCM = Self.make48kPCM16LE(seconds: 65)
        let prefixPCM = fullPCM.prefix(35 * 48_000 * 2)

        let baseline = try await runParakeetLane(fullPCM: fullPCM, growingPrefixPCM: nil)
        #expect(!baseline.appliedPrints.isEmpty)

        // Case A: Deleted work/clips.pcm after precompute -> must discard precompute and decode afresh, preserving voiceprints.
        let deleted = try await runParakeetLane(fullPCM: fullPCM, growingPrefixPCM: prefixPCM) { clipsURL in
            try FileManager.default.removeItem(at: clipsURL)
        }
        #expect(deleted.precomputeCheckpointsSaved >= 1)
        #expect(deleted.postStopDecodeCalls == baseline.postStopDecodeCalls,
                "Deleted clips.pcm must discard precompute and run a full decode instead of dropping voice identification")
        #expect(deleted.appliedPrints.count == baseline.appliedPrints.count)
        for (a, b) in zip(deleted.appliedPrints, baseline.appliedPrints) {
            #expect(a.vector == b.vector)
            #expect(a.speechSeconds == b.speechSeconds)
        }

        // Case B: Truncated work/clips.pcm after precompute -> must discard precompute and decode afresh, preserving voiceprints.
        let truncated = try await runParakeetLane(fullPCM: fullPCM, growingPrefixPCM: prefixPCM) { clipsURL in
            try Data(repeating: 0, count: 4).write(to: clipsURL)
        }
        #expect(truncated.precomputeCheckpointsSaved >= 1)
        #expect(truncated.postStopDecodeCalls == baseline.postStopDecodeCalls,
                "Truncated clips.pcm must discard precompute and run a full decode")
        #expect(truncated.appliedPrints.count == baseline.appliedPrints.count)
        for (a, b) in zip(truncated.appliedPrints, baseline.appliedPrints) {
            #expect(a.vector == b.vector)
            #expect(a.speechSeconds == b.speechSeconds)
        }
    }

    @Test func thermalMemoryBackgroundBudgetPreemptionAndNonPrecomputeModesAllocateZeroModels() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let modelsRoot = dir.appendingPathComponent("models", isDirectory: true)
        try Self.installSparseModel(ModelCatalog.parakeet, in: modelsRoot)
        let store = try NoteStore(root: dir.appendingPathComponent("notes", isDirectory: true))
        let note = Note(title: "Guard", audioFilename: "capture.caf")
        try await store.save(note)
        let cafURL = store.audioURL(for: note)
        try Self.writeCAF(to: cafURL, pcm: Self.make48kPCM16LE(seconds: 35), finalized: false)

        let checkpoints = CheckpointFiles(notes: store)
        let verifier = ModelVerifier()
        verifier.markVerified(ModelCatalog.parakeet, in: modelsRoot)
        let models = ParakeetTranscriber.Models(root: modelsRoot, verifier: verifier)
        let nativeCalls = Mutex(0)
        let runtime = SpeechRuntime(
            makeDecoder: { _ in nativeCalls.withLock { $0 += 1 }; return BurstRecognizer() },
            makeDetector: { _ in nativeCalls.withLock { $0 += 1 }; return BurstDetector() }
        )

        // 1. recordOnly and afterStop allocate zero native models.
        for mode: TranscriptionMode in [.recordOnly, .afterStop] {
            let pre = CAFPrefixPrecomputer(
                checkpoints: checkpoints,
                budget: NativeBudget(),
                mode: { mode },
                engine: { .parakeet(.init(models: models, runtime: runtime)) },
                pressure: PrecomputePressure(isAppActive: { true }, thermalState: { .nominal }, availableMemory: { 2 << 30 })
            )
            await pre.runOnce(noteID: note.id, captureURL: cafURL)
            #expect(nativeCalls.withLock { $0 } == 0, "\(mode) must allocate zero native models")
            #expect(!checkpoints.exists(note.id))
        }

        // 2. Thermal .serious yields immediately without allocating models.
        do {
            let pre = CAFPrefixPrecomputer(
                checkpoints: checkpoints,
                budget: NativeBudget(),
                mode: { .transcribeWhileRecording },
                engine: { .parakeet(.init(models: models, runtime: runtime)) },
                pressure: PrecomputePressure(isAppActive: { true }, thermalState: { .serious }, availableMemory: { 2 << 30 })
            )
            await pre.runOnce(noteID: note.id, captureURL: cafURL)
            #expect(nativeCalls.withLock { $0 } == 0)
        }

        // 3. Low availableMemory() yields immediately without allocating models.
        do {
            let pre = CAFPrefixPrecomputer(
                checkpoints: checkpoints,
                budget: NativeBudget(),
                mode: { .transcribeWhileRecording },
                engine: { .parakeet(.init(models: models, runtime: runtime)) },
                pressure: PrecomputePressure(isAppActive: { true }, thermalState: { .nominal }, availableMemory: { 10 << 20 })
            )
            await pre.runOnce(noteID: note.id, captureURL: cafURL)
            #expect(nativeCalls.withLock { $0 } == 0)
        }

        // 4. App backgrounding yields immediately without allocating models.
        do {
            let pre = CAFPrefixPrecomputer(
                checkpoints: checkpoints,
                budget: NativeBudget(),
                mode: { .transcribeWhileRecording },
                engine: { .parakeet(.init(models: models, runtime: runtime)) },
                pressure: PrecomputePressure(isAppActive: { false }, thermalState: { .nominal }, availableMemory: { 2 << 30 })
            )
            await pre.runOnce(noteID: note.id, captureURL: cafURL)
            #expect(nativeCalls.withLock { $0 } == 0)
        }

        // 5. Held NativeBudget (saved-audio queue preemption) yields immediately without blocking or allocating models.
        do {
            let budget = NativeBudget()
            try await budget.acquire()
            defer { budget.release() }
            let pre = CAFPrefixPrecomputer(
                checkpoints: checkpoints,
                budget: budget,
                mode: { .transcribeWhileRecording },
                engine: { .parakeet(.init(models: models, runtime: runtime)) },
                pressure: PrecomputePressure(isAppActive: { true }, thermalState: { .nominal }, availableMemory: { 2 << 30 })
            )
            await pre.runOnce(noteID: note.id, captureURL: cafURL)
            #expect(nativeCalls.withLock { $0 } == 0)
        }
    }

    // MARK: - Lane runners & deterministic fakes

    private struct ParakeetLaneResult {
        let note: Note
        let provenance: TranscriptProvenance?
        let appliedPrints: [SpeakerPrint]
        let precomputeCheckpointsSaved: Int
        let postStopDecodeCalls: Int
    }

    private func runParakeetLane(
        fullPCM: Data,
        growingPrefixPCM: Data?,
        tamperClipsAfterPrecompute: ((URL) throws -> Void)? = nil
    ) async throws -> ParakeetLaneResult {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let modelsRoot = dir.appendingPathComponent("models", isDirectory: true)
        try Self.installSparseModel(ModelCatalog.parakeet, in: modelsRoot)
        let store = try NoteStore(root: dir.appendingPathComponent("notes", isDirectory: true))
        var note = Note(title: "Meeting", audioFilename: "capture.caf")
        note.duration = Double(fullPCM.count / 2) / 48_000.0
        try await store.save(note)
        let cafURL = store.audioURL(for: note)

        let checkpoints = CheckpointFiles(notes: store)
        let provenance = ProvenanceFiles(notes: store)
        let verifier = ModelVerifier()
        verifier.markVerified(ModelCatalog.parakeet, in: modelsRoot)
        let models = ParakeetTranscriber.Models(root: modelsRoot, verifier: verifier)
        let budget = NativeBudget()

        let speakerEngines = DeterministicSpeakerEngines()
        let analyzer = DeterministicSpeakerAnalyzer(engines: speakerEngines)
        let savedCount = Mutex(0)

        if let prefix = growingPrefixPCM {
            try Self.writeCAF(to: cafURL, pcm: prefix, finalized: false)
            let preRuntime = SpeechRuntime(makeDecoder: { _ in BurstRecognizer() }, makeDetector: { _ in BurstDetector() })
            let pre = CAFPrefixPrecomputer(
                checkpoints: checkpoints,
                budget: budget,
                mode: { .transcribeWhileRecording },
                engine: {
                    .parakeet(.init(
                        models: models,
                        runtime: preRuntime,
                        speakerEngines: { speakerEngines },
                        identifySpeakers: { true },
                        printsReady: { true }
                    ))
                },
                pressure: PrecomputePressure(isAppActive: { true }, thermalState: { .nominal }, availableMemory: { 2 << 30 }),
                safetyMarginFrames: 4_800,
                onCheckpointSaved: { _, _ in savedCount.withLock { $0 += 1 } }
            )
            await pre.runOnce(noteID: note.id, captureURL: cafURL)
            if let tamperClipsAfterPrecompute, let clipsURL = checkpoints.clipsURL(for: note.id) {
                try tamperClipsAfterPrecompute(clipsURL)
            }
        }

        // Stop finalizes the full CAF file (changing file length + mtime + data chunk header).
        try Self.writeCAF(to: cafURL, pcm: fullPCM, finalized: true)

        let postDecodes = Mutex(0)
        let postRuntime = SpeechRuntime(
            makeDecoder: { _ in BurstRecognizer(onDecode: { postDecodes.withLock { $0 += 1 } }) },
            makeDetector: { _ in BurstDetector() }
        )
        let transcriber = ParakeetTranscriber(models: models, runtime: postRuntime, availableMemory: { 2 << 30 }, thread: .speech)
        let appliedPrints = Mutex<[SpeakerPrint]>([])
        let host = TestJobHost(store: store, identifySpeakers: true) { analysis in
            appliedPrints.withLock { $0 = analysis.prints }
        }
        let jobRunner = TranscriptionJob(
            notes: store,
            transcriber: transcriber,
            analyzer: analyzer,
            checkpoints: checkpoints,
            provenance: provenance,
            host: host,
            clock: SystemClock(),
            budget: budget,
            availableMemory: { 2 << 30 }
        )

        let job = Job(noteID: note.id, seq: 1, kind: .transcribe, state: .running, language: "", enqueuedAt: Date())
        let outcome = await jobRunner.run(job, stop: StopSignal()) { _ in }
        #expect(outcome == .done)

        let finalNote = try #require(await store.note(note.id))
        return ParakeetLaneResult(
            note: finalNote,
            provenance: provenance.provenance(for: finalNote),
            appliedPrints: appliedPrints.withLock { $0 },
            precomputeCheckpointsSaved: savedCount.withLock { $0 },
            postStopDecodeCalls: postDecodes.withLock { $0 }
        )
    }

    private struct WhistleLaneResult {
        let outcome: JobOutcome
        let note: Note
        let provenance: TranscriptProvenance?
        let precomputeCheckpointsSaved: Int
        let postStopEarliestFrameRead: Int64
    }

    private func runWhistleLane(fullPCM: Data, growingPrefixPCM: Data?, wordEndOverrunSeconds: Double = -0.05) async throws -> WhistleLaneResult {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try NoteStore(root: dir.appendingPathComponent("notes", isDirectory: true))
        var note = Note(title: "Whistle", audioFilename: "capture.caf")
        note.duration = Double(fullPCM.count / 2) / 48_000.0
        try await store.save(note)
        let cafURL = store.audioURL(for: note)

        let checkpoints = CheckpointFiles(notes: store)
        let provenance = ProvenanceFiles(notes: store)
        let budget = NativeBudget()
        let capability = WhistleCapability(arm64: true, operatingSystemSupported: true, cpuSupported: true,
                                           bundleVerified: true, pipelineAccepted: true, deviceAccepted: true)
        let backend = Self.deterministicWhistleBackend(wordEndOverrunSeconds: wordEndOverrunSeconds)
        let savedCount = Mutex(0)

        if let prefix = growingPrefixPCM {
            try Self.writeCAF(to: cafURL, pcm: prefix, finalized: false)
            let pre = CAFPrefixPrecomputer(
                checkpoints: checkpoints,
                budget: budget,
                mode: { .transcribeWhileRecording },
                engine: { .whistle(.init(acceptance: { capability }, backend: backend, skipBundleVerification: true)) },
                pressure: PrecomputePressure(isAppActive: { true }, thermalState: { .nominal }, availableMemory: { 2 << 30 }),
                safetyMarginFrames: 4_800,
                onCheckpointSaved: { _, _ in savedCount.withLock { $0 += 1 } }
            )
            await pre.runOnce(noteID: note.id, captureURL: cafURL)
        }

        try Self.writeCAF(to: cafURL, pcm: fullPCM, finalized: true)

        let earliestRead = Mutex<Int64?>(nil)
        let trace = WhistleTranscriber.Trace(
            read: { range in
                earliestRead.withLock { current in
                    current = current.map { min($0, range.lowerBound) } ?? range.lowerBound
                }
            },
            submitted: { _ in },
            resultReady: { _ in }
        )
        let transcriber = WhistleTranscriber(
            acceptance: { capability },
            availableMemory: { 2 << 30 },
            trace: trace,
            backend: backend,
            skipBundleVerification: true
        )
        let host = TestJobHost(store: store, identifySpeakers: false) { _ in }
        let jobRunner = TranscriptionJob(
            notes: store,
            transcriber: transcriber,
            analyzer: NoSpeakersAnalyzer(),
            checkpoints: checkpoints,
            provenance: provenance,
            host: host,
            clock: SystemClock(),
            budget: budget,
            availableMemory: { 2 << 30 }
        )

        let job = Job(noteID: note.id, seq: 1, kind: .transcribe, state: .running, language: "", enqueuedAt: Date())
        let outcome = await jobRunner.run(job, stop: StopSignal()) { _ in }
        let finalNote = try #require(await store.note(note.id))
        return WhistleLaneResult(
            outcome: outcome,
            note: finalNote,
            provenance: provenance.provenance(for: finalNote),
            precomputeCheckpointsSaved: savedCount.withLock { $0 },
            postStopEarliestFrameRead: earliestRead.withLock { $0 ?? 0 }
        )
    }

    private func runWhistleJobWithRawCheckpoint(
        fullPCM: Data,
        mainJSON: String,
        backupJSON: String?
    ) async throws -> (outcome: JobOutcome, note: Note, earliestFrameRead: Int64) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try NoteStore(root: dir.appendingPathComponent("notes", isDirectory: true))
        var note = Note(title: "WhistleRaw", audioFilename: "capture.caf")
        note.duration = Double(fullPCM.count / 2) / 48_000.0
        try await store.save(note)
        let cafURL = store.audioURL(for: note)
        try Self.writeCAF(to: cafURL, pcm: fullPCM, finalized: true)

        let checkpoints = CheckpointFiles(notes: store)
        let folder = checkpoints.directory(for: note.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(mainJSON.utf8).write(to: folder.appendingPathComponent(CheckpointFiles.filename))
        if let backupJSON {
            try Data(backupJSON.utf8).write(to: folder.appendingPathComponent(CheckpointFiles.backupFilename))
        }

        let capability = WhistleCapability(arm64: true, operatingSystemSupported: true, cpuSupported: true,
                                           bundleVerified: true, pipelineAccepted: true, deviceAccepted: true)
        let backend = Self.deterministicWhistleBackend()
        let earliestRead = Mutex<Int64?>(nil)
        let trace = WhistleTranscriber.Trace(
            read: { range in
                earliestRead.withLock { current in
                    current = current.map { min($0, range.lowerBound) } ?? range.lowerBound
                }
            },
            submitted: { _ in },
            resultReady: { _ in }
        )
        let transcriber = WhistleTranscriber(
            acceptance: { capability },
            availableMemory: { 2 << 30 },
            trace: trace,
            backend: backend,
            skipBundleVerification: true
        )
        let jobRunner = TranscriptionJob(
            notes: store,
            transcriber: transcriber,
            analyzer: NoSpeakersAnalyzer(),
            checkpoints: checkpoints,
            provenance: ProvenanceFiles(notes: store),
            host: TestJobHost(store: store, identifySpeakers: false) { _ in },
            clock: SystemClock(),
            budget: NativeBudget(),
            availableMemory: { 2 << 30 }
        )

        let job = Job(noteID: note.id, seq: 1, kind: .transcribe, state: .running, language: "", enqueuedAt: Date())
        let outcome = await jobRunner.run(job, stop: StopSignal()) { _ in }
        let finalNote = try #require(await store.note(note.id))
        return (outcome, finalNote, earliestRead.withLock { $0 ?? 0 })
    }

    private static func deterministicWhistleBackend(wordEndOverrunSeconds: Double = -0.05) -> WhistleSessionBackend {
        let zeroVADState: WhistleVAD.State = {
            let filterData = try! JSONEncoder().encode(SpeechInputFilter())
            let filterJSON = String(decoding: filterData, as: UTF8.self)
            let json = #"{"filter":\#(filterJSON),"recurrent":[0]}"#
            return try! JSONDecoder().decode(WhistleVAD.State.self, from: Data(json.utf8))
        }()
        return WhistleSessionBackend(
            makeVAD: { _ in
                WhistleSessionBackend.VADHandle(
                    probability: { frame in
                        let peak = frame.map(abs).max() ?? 0
                        return peak >= 0.01 ? 0.9 : 0.05
                    },
                    state: { zeroVADState },
                    restore: { _ in }
                )
            },
            prepare: { _, _ in },
            transcribe: { samples, _, _, submitted, resultReady in
                submitted?()
                let dur = Double(samples.count) / 16_000.0
                let peakBucket = Int(((samples.map(abs).max() ?? 0) * 1000).rounded())
                let text = "seg\(samples.count)_\(peakBucket)"
                let end = max(0.1, dur + wordEndOverrunSeconds)
                let json = #"{"text":"\#(text)","language":"en","words":[{"word":"\#(text)","start":0.05,"end":\#(end),"probability":0.99}]}"#
                let res = try WhistleResult.parse(Data(json.utf8), samples: samples.count)
                await resultReady?()
                return res
            },
            close: { true }
        )
    }
}

// MARK: - Deterministic test doubles

private final class BurstRecognizer: SpeechDecoding {
    let onDecode: (@Sendable () -> Void)?
    init(onDecode: (@Sendable () -> Void)? = nil) { self.onDecode = onDecode }
    func decode(_ samples: [Float]) throws -> RecognizedTokens {
        onDecode?()
        let rate = Limits.asrRate
        var tokens: [String] = []
        var timestamps: [Float] = []
        var durations: [Float] = []
        let seconds = max(1, samples.count / rate)
        for s in 0..<seconds {
            let lo = s * rate
            let hi = min(samples.count, (s + 1) * rate)
            let peak = samples[lo..<hi].map(abs).max() ?? 0
            if peak >= 0.01 {
                let bucket = Int((peak * 100).rounded())
                tokens.append("▁b\(bucket)")
                timestamps.append(Float(s) + 0.3)
                durations.append(0.25)
            }
        }
        return RecognizedTokens(text: tokens.joined(), tokens: tokens, timestamps: timestamps, durations: durations)
    }
}

private final class BurstDetector: SpeechDetecting, @unchecked Sendable {
    private var fed: [Float] = []
    private var segments: [SpeechFeed.Segment] = []
    private var open: Int?
    func reset() { fed = []; segments = []; open = nil }
    func acceptWaveform(_ window: [Float]) {
        let start = fed.count
        fed += window
        let speech = window.contains { abs($0) >= 0.01 }
        if speech, open == nil { open = start }
        if !speech, let first = open { segments.append(.init(first, Array(fed[first..<start]))); open = nil }
    }
    func empty() -> Bool { segments.isEmpty }
    func front() -> SpeechFeed.Segment { segments[0] }
    func pop() { segments.removeFirst() }
    func flush() { if let first = open { segments.append(.init(first, Array(fed[first...]))); open = nil } }
}

private final class DeterministicDiarizer: StreamingDiarizer, @unchecked Sendable {
    var turns: [DiarizerTurn] = []
    var elapsedMs: Int64 = 0
    var state: DiarizerState { DiarizerState(cache: [0.5, -0.25], elapsedMs: elapsedMs, turns: turns) }

    init(restored: DiarizerState?) {
        if let restored {
            turns = restored.turns
            elapsedMs = restored.elapsedMs
        }
    }

    func process(_ audio: PcmAudio, startMs: Int64) throws -> [DiarizerTurn] {
        let durationMs = Int64(audio.samples.count) * 1000 / Int64(audio.sampleRate)
        let endMs = startMs + durationMs
        let split: Int64 = 35_000
        var windowTurns: [DiarizerTurn] = []
        if startMs < split {
            windowTurns.append(DiarizerTurn(startMs, min(endMs, split), 0))
        }
        if endMs > split {
            windowTurns.append(DiarizerTurn(max(startMs, split), endMs, 1))
        }
        turns.append(contentsOf: windowTurns)
        elapsedMs += 10
        return windowTurns
    }
}

private struct DeterministicSpeakerEngines: SpeakerEngines {
    func openDiarizer(restored: DiarizerState?) throws -> any StreamingDiarizer {
        DeterministicDiarizer(restored: restored)
    }

    func prints(_ audio: any PcmSource, windows: [String: [PrintWindow]],
                active: () throws -> Void) throws -> [String: Voiceprint] {
        var result: [String: Voiceprint] = [:]
        for (speaker, ranges) in windows {
            try active()
            var totalSamples = 0
            for range in ranges {
                let data = try audio.read(range.startSample, range.endSample - range.startSample)
                totalSamples += data.count
            }
            let slot: Float = speaker.hasSuffix("_2") ? 2.0 : 1.0
            let vector = [Float](repeating: slot / Float(VoiceprintModel.dimension).squareRoot(), count: VoiceprintModel.dimension)
            result[speaker] = Voiceprint(vector: vector, seconds: Double(totalSamples) / 16_000.0)
        }
        return result
    }

    func run<Value: Sendable>(_ work: @Sendable () throws -> Value) async throws -> Value {
        try work()
    }
}

private struct DeterministicSpeakerAnalyzer: SpeakerAnalyzing {
    let engines: any SpeakerEngines
    var turns: [SpeakerTurn] = []
    var beforeAnalysis: (@Sendable () async -> Void)?
    var modelInstallBytes: Int64 { 0 }
    func modelStatus() async -> ModelPartStatus {
        await beforeAnalysis?()
        return .ready
    }
    func refreshModelStatus() async -> ModelPartStatus { .ready }
    func printsReady() async -> Bool { true }
    func installModels(progress: @escaping @Sendable (InstallProgress) -> Void) async throws {}
    func analyze(url: URL, words: [Word], allowDownload: Bool,
                 progress: @escaping @Sendable (SpeakerAnalysisEvent) -> Void) async throws -> SpeakerAnalysis {
        SpeakerAnalysis(turns: turns, prints: [])
    }
    func streamingEngines() async -> (any SpeakerEngines)? { engines }
}

private struct NoSpeakersAnalyzer: SpeakerAnalyzing {
    var modelInstallBytes: Int64 { 0 }
    func modelStatus() async -> ModelPartStatus { .notDownloaded }
    func refreshModelStatus() async -> ModelPartStatus { .notDownloaded }
    func printsReady() async -> Bool { false }
    func installModels(progress: @escaping @Sendable (InstallProgress) -> Void) async throws {}
    func analyze(url: URL, words: [Word], allowDownload: Bool,
                 progress: @escaping @Sendable (SpeakerAnalysisEvent) -> Void) async throws -> SpeakerAnalysis {
        SpeakerAnalysis(turns: [], prints: [])
    }
}

private struct TestJobHost: TranscriptionJobHost {
    let store: NoteStore
    let identifySpeakers: Bool
    let onApply: @Sendable (SpeakerAnalysis) -> Void

    func jobSettings() async -> JobSettings {
        JobSettings(allowSpeechDownload: false, identifySpeakers: identifySpeakers, allowSpeakerDownload: false)
    }

    func applySpeakers(_ analysis: SpeakerAnalysis, to noteID: UUID, generation: Int) async throws {
        onApply(analysis)
        _ = try await store.mutate(noteID) { note in
            if let transcript = analysis.transcript {
                note.transcript = transcript
            } else if !analysis.turns.isEmpty {
                let assigned = SpeakerAttribution.assign(note.transcript, turns: analysis.turns)
                note.transcript = analysis.normalizeQuotes ? CohereFinal.normalizeQuotes(assigned) : assigned
            }
        }
    }
}
