import Foundation
import Synchronization
import Testing
import ZirmetoCore
import ZirmetoEngine
import ZirmetoNotebook
import ZirmetoWhistle
@testable import ZirmetoInference

/// Deterministic tests proving Cohere recording-time VAD/resampler cursor persistence (`cohere-cursor.plist`)
/// lets Stop seek past verified closed spans with zero 0:00 re-VAD/re-resample, matches cold 0:00 output
/// identically, and falls back safely to 0:00 on any mismatch or cache miss.
@Suite(.serialized) struct CohereCursorResumeTests {
    private final class DeterministicDecoder: CohereDecoding {
        let selectedBackend: String
        let onDecode: @Sendable ([Float]) -> Void

        init(backend: String = "metal", onDecode: @escaping @Sendable ([Float]) -> Void = { _ in }) {
            self.selectedBackend = backend
            self.onDecode = onDecode
        }

        func decode(_ samples: [Float], language: String?) throws -> CohereRecognizedWords {
            onDecode(samples)
            let durationMs = max(200, Int64(samples.count) * 1000 / Int64(CohereFinal.rate))
            let tag = String(CohereFinal.pcmSHA256(samples).prefix(8))
            let half = durationMs / 2
            return CohereRecognizedWords(
                text: "span_\(tag) tail_\(tag)",
                words: [
                    .init(text: "span_\(tag)", startMs: 100, endMs: max(150, half - 50)),
                    .init(text: "tail_\(tag)", startMs: max(160, half), endMs: max(200, durationMs - 50)),
                ]
            )
        }
    }

    private static func makeZeroVADState() -> WhistleVAD.State {
        let filterData = try! JSONEncoder().encode(SpeechInputFilter())
        let filterJSON = String(decoding: filterData, as: UTF8.self)
        let json = #"{"filter":\#(filterJSON),"recurrent":[0]}"#
        return try! JSONDecoder().decode(WhistleVAD.State.self, from: Data(json.utf8))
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

    /// Generates 48 kHz mono PCM16LE bytes with voiced sine tones in `voicedRanges` (seconds) and silence elsewhere.
    private static func synthPCM48k(seconds: Int, voicedRanges: [Range<Double>]) -> Data {
        let rate = 48_000
        let total = seconds * rate
        var data = Data(capacity: total * 2)
        for i in 0..<total {
            let t = Double(i) / Double(rate)
            let voiced = voicedRanges.contains { $0.contains(t) }
            let sample: Int16 = voiced ? Int16((sin(2 * .pi * 440.0 * t) * 16_000.0).rounded()) : 0
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    private static func installModels(in root: URL) throws -> ModelVerifier {
        let verifier = ModelVerifier { _, _, _ in String(repeating: "0", count: 64) }
        for model in [ModelCatalog.cohereNano, ModelCatalog.vad] {
            try HeadStartPrecomputeTests.installSparseModel(model, in: root)
            verifier.markVerified(model, in: root)
        }
        return verifier
    }

    private final class Counters: Sendable {
        let vad = Mutex(0)
        let decode = Mutex(0)
        let earliestRead = Mutex<Int64?>(nil)
    }

    private static func makeTranscriber(
        root: URL,
        verifier: ModelVerifier,
        vadIdentity: String = "test-silero-v6.3",
        counters: Counters = Counters(),
        backend: String = "metal",
        preferMetal: Bool = true,
        availableMemory: @escaping @Sendable () -> Int64? = { 2 << 30 },
        onMakeDecoder: @escaping @Sendable () -> Void = {},
        onVADFrame: @escaping @Sendable (Int) -> Void = { _ in }
    ) -> CohereTranscriber {
        let zeroState = makeZeroVADState()
        let runtime = CohereSpeechRuntime(
            makeDecoder: { _ in
                onMakeDecoder()
                return DeterministicDecoder(backend: backend) { _ in
                    counters.decode.withLock { $0 += 1 }
                }
            },
            makeDetector: { _ in throw JobFailure.model }
        )
        let models = CohereTranscriber.Models(root: root, verifier: verifier)
        return CohereTranscriber(
            models: models,
            runtime: runtime,
            vadHandleFactory: { _ in
                CohereVADHandle(
                    identity: vadIdentity,
                    probability: { frame in
                        let count = counters.vad.withLock { c -> Int in
                            c += 1
                            return c
                        }
                        onVADFrame(count)
                        let peak = frame.map(abs).max() ?? 0
                        return peak >= 0.02 ? 0.95 : 0.05
                    },
                    state: { zeroState },
                    restore: { _ in }
                )
            },
            onAudioRead: { range in
                counters.earliestRead.withLock { current in
                    current = current.map { min($0, range.lowerBound) } ?? range.lowerBound
                }
            },
            languageClassifier: { nil },
            availableMemory: availableMemory,
            physicalCores: { 4 },
            preferMetal: preferMetal,
            thread: .speech
        )
    }

    private static func makePrecomputer(
        checkpoints: CheckpointFiles,
        transcriber: CohereTranscriber,
        onLiveWords: (@Sendable (UUID, [DraftWord], SpeechRecognizer) -> Void)? = nil
    ) -> CAFPrefixPrecomputer {
        CAFPrefixPrecomputer(
            checkpoints: checkpoints,
            budget: NativeBudget(),
            mode: { .transcribeWhileRecording },
            engine: { .cohere(transcriber) },
            pressure: PrecomputePressure(
                isAppActive: { true },
                thermalState: { .nominal },
                availableMemory: { 2 << 30 },
                hasForegroundSavedJob: { false },
                isLowPowerModeEnabled: { false },
                physicalMemory: { 8 << 30 },
                isMemoryWarningActive: { false }
            ),
            safetyMarginFrames: 4_800,
            pollInterval: .milliseconds(50),
            whistleCheckpointIntervalSeconds: 1,
            onLiveWords: onLiveWords
        )
    }

    @Test func stopSeeksPastVerifiedClosedSpansAndMatchesColdScanIdentically() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-cursor-\(UUID().uuidString)")
        let modelsRoot = tmp.appendingPathComponent("models", isDirectory: true)
        let noteID = UUID()
        let noteDir = tmp.appendingPathComponent("notes/\(noteID.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: noteDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let verifier = try Self.installModels(in: modelsRoot)
        let checkpoints = CheckpointFiles(noteDirectory: { id in tmp.appendingPathComponent("notes/\(id.uuidString)", isDirectory: true) })
        let captureURL = noteDir.appendingPathComponent("capture.caf")

        // 7-second 48 kHz recording:
        // Span 1: 0.2s..1.4s voiced, then silence -> closes well before 3.0s
        // Tail (appended after precompute): 4.2s..5.6s voiced, then silence
        let fullPCM = Self.synthPCM48k(seconds: 8, voicedRanges: [0.2..<1.4, 4.2..<5.6])
        let prefixBytes = 4 * 48_000 * 2 // first 4 seconds present during recording
        try Self.writeCAF(to: captureURL, pcm: Data(fullPCM.prefix(prefixBytes)), finalized: false)

        // 1. Live recording precompute over the first 4 seconds (safeThrough = 4s - 0.1s = 3.9s -> cursor saved at 3.0s).
        let liveCounters = Counters()
        let liveTranscriber = Self.makeTranscriber(root: modelsRoot, verifier: verifier, counters: liveCounters)
        let precomputer = Self.makePrecomputer(checkpoints: checkpoints, transcriber: liveTranscriber)
        await precomputer.runOnce(noteID: noteID, captureURL: captureURL)

        #expect(liveCounters.decode.withLock { $0 } == 1, "span 1 closed and decoded during recording")
        let cursorURL = try #require(checkpoints.cohereCursorURL(for: noteID))
        #expect(CohereCursorCheckpoint.hasData(at: cursorURL), "cursor checkpoint persisted alongside raw cache")
        let savedCursor = try #require(CohereCursorCheckpoint.load(from: cursorURL))
        #expect(savedCursor.sourceFrame == 3 * 48_000, "cursor landed on exact 3.0 s whole-second boundary")
        #expect(savedCursor.closedSpanCount == 1)
        let spansURL = try #require(checkpoints.cohereSpansURL(for: noteID))
        let persistedSpans = try #require(CohereClosedSpanLog.readPrefix(
            from: spansURL, count: savedCursor.closedSpanCount, byteLength: savedCursor.closedSpansByteLength
        ))
        #expect(persistedSpans.count == 1)
        #expect(precomputer.hasPrecomputeCheckpoint(for: noteID))

        // 2. Finalize capture.caf with the full 7 seconds (prefix untouched + 3 seconds of new tail).
        try Self.writeCAF(to: captureURL, pcm: fullPCM, finalized: true)

        // 3. Warm Stop-time transcription: must seek directly to 3.0 s, never read frame 0, and only decode span 2.
        let warmCounters = Counters()
        let warmTranscriber = Self.makeTranscriber(root: modelsRoot, verifier: verifier, counters: warmCounters)
        let reported = Mutex<[[TranscriptPassage]]>([])
        let warmResult = try await warmTranscriber.transcribe(
            TranscriptionRequest(url: captureURL, language: "", allowDownload: false),
            events: { event in
                if case .passages(let passages) = event { reported.withLock { $0.append(passages) } }
            }
        )
        // The draft takes over from the live words with all of them, not with the first passage alone.
        let reports = reported.withLock { $0 }
        #expect(reports.map { $0.map(\.number) } == [[0, 1]])
        #expect(reports.joined().flatMap(\.words).map(\.text) == warmResult.segments.flatMap(\.words).map(\.text))

        // 4. Cold 0:00 transcription on an identical copy with no work/ directory.
        let coldDir = tmp.appendingPathComponent("cold", isDirectory: true)
        try FileManager.default.createDirectory(at: coldDir, withIntermediateDirectories: true)
        let coldURL = coldDir.appendingPathComponent("capture.caf")
        try Self.writeCAF(to: coldURL, pcm: fullPCM, finalized: true)

        let coldCounters = Counters()
        let coldTranscriber = Self.makeTranscriber(root: modelsRoot, verifier: verifier, counters: coldCounters)
        let coldResult = try await coldTranscriber.transcribe(
            TranscriptionRequest(url: coldURL, language: "", allowDownload: false),
            events: { _ in }
        )

        // Verify Stop sought directly past the 3.0 s cursor (allowing only WhistleAudioReader's 100 ms context padding).
        let warmFirstFrame = try #require(warmCounters.earliestRead.withLock { $0 })
        let coldFirstFrame = try #require(coldCounters.earliestRead.withLock { $0 })
        #expect(coldFirstFrame == 0)
        #expect(warmFirstFrame >= 3 * 48_000 - 4_800, "Stop must seek directly to cursor instead of reading from 0:00 (read at \(warmFirstFrame))")

        // Verify VAD ran only on the tail (~4 s) instead of the full 7 s.
        let warmVAD = warmCounters.vad.withLock { $0 }
        let coldVAD = coldCounters.vad.withLock { $0 }
        #expect(warmVAD < coldVAD * 2 / 3, "Stop must not re-VAD the verified prefix (warm=\(warmVAD), cold=\(coldVAD))")

        // Verify only the new tail span was decoded (span 1 came from cohere-raw-cache.jsonl).
        #expect(warmCounters.decode.withLock { $0 } == 1)
        #expect(coldCounters.decode.withLock { $0 } == 2)

        // Verify exact output equivalence between warm cursor resume and cold 0:00 scan.
        #expect(warmResult.segments.map(\.text) == coldResult.segments.map(\.text))
        #expect(warmResult.segments.flatMap(\.words).map(\.text) == coldResult.segments.flatMap(\.words).map(\.text))
        #expect(warmResult.segments.flatMap(\.words).map(\.start) == coldResult.segments.flatMap(\.words).map(\.start))
        #expect(warmResult.segments.flatMap(\.words).map(\.end) == coldResult.segments.flatMap(\.words).map(\.end))
        #expect(warmResult.reportedLanguage == coldResult.reportedLanguage)
        #expect(warmResult.recognitionProfile == coldResult.recognitionProfile)
        #expect(warmResult.segmentation == coldResult.segmentation)
    }

    @Test func corruptedPrefixOrMissingCacheOrMismatchedVADFallsBackSafelyToZeroScan() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-cursor-fallback-\(UUID().uuidString)")
        let modelsRoot = tmp.appendingPathComponent("models", isDirectory: true)
        let noteID = UUID()
        let noteDir = tmp.appendingPathComponent("notes/\(noteID.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: noteDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let verifier = try Self.installModels(in: modelsRoot)
        let checkpoints = CheckpointFiles(noteDirectory: { id in tmp.appendingPathComponent("notes/\(id.uuidString)", isDirectory: true) })
        let captureURL = noteDir.appendingPathComponent("capture.caf")

        let fullPCM = Self.synthPCM48k(seconds: 6, voicedRanges: [0.2..<1.4, 3.8..<4.8])
        try Self.writeCAF(to: captureURL, pcm: Data(fullPCM.prefix(4 * 48_000 * 2)), finalized: false)

        let liveTranscriber = Self.makeTranscriber(root: modelsRoot, verifier: verifier)
        await Self.makePrecomputer(checkpoints: checkpoints, transcriber: liveTranscriber)
            .runOnce(noteID: noteID, captureURL: captureURL)

        let cursorURL = try #require(checkpoints.cohereCursorURL(for: noteID))
        let cacheURL = try #require(checkpoints.cohereCacheURL(for: noteID))
        #expect(CohereCursorCheckpoint.hasData(at: cursorURL))
        #expect(CohereDiskRawCache.hasData(at: cacheURL))

        try Self.writeCAF(to: captureURL, pcm: fullPCM, finalized: true)

        // Case 1: Mismatched VAD model identity -> falls back to 0:00 scan.
        let vadMismatchCounters = Counters()
        let vadMismatchTranscriber = Self.makeTranscriber(
            root: modelsRoot, verifier: verifier, vadIdentity: "different-vad-sha256", counters: vadMismatchCounters
        )
        let vadMismatchResult = try await vadMismatchTranscriber.transcribe(
            TranscriptionRequest(url: captureURL, language: "", allowDownload: false),
            events: { _ in }
        )
        #expect(vadMismatchCounters.earliestRead.withLock { $0 } == 0, "mismatched VAD identity must fall back to 0:00")
        #expect(vadMismatchResult.segments.flatMap(\.words).count == 4)

        // Case 2: Missing raw cache entry for closed span -> falls back to 0:00 scan and decodes all spans.
        try FileManager.default.removeItem(at: cacheURL)
        let cacheMissCounters = Counters()
        let cacheMissTranscriber = Self.makeTranscriber(root: modelsRoot, verifier: verifier, counters: cacheMissCounters)
        let cacheMissResult = try await cacheMissTranscriber.transcribe(
            TranscriptionRequest(url: captureURL, language: "", allowDownload: false),
            events: { _ in }
        )
        #expect(cacheMissCounters.earliestRead.withLock { $0 } == 0, "missing cached span must fall back to 0:00")
        #expect(cacheMissCounters.decode.withLock { $0 } == 2)
        #expect(cacheMissResult.segments.map(\.text) == vadMismatchResult.segments.map(\.text))

        // Case 3: Modified CAF prefix (SHA-256 mismatch) -> falls back to 0:00 scan.
        var tamperedPCM = fullPCM
        tamperedPCM[100] ^= 0xFF
        try Self.writeCAF(to: captureURL, pcm: tamperedPCM, finalized: true)
        let tamperCounters = Counters()
        let tamperTranscriber = Self.makeTranscriber(root: modelsRoot, verifier: verifier, counters: tamperCounters)
        _ = try await tamperTranscriber.transcribe(
            TranscriptionRequest(url: captureURL, language: "", allowDownload: false),
            events: { _ in }
        )
        #expect(tamperCounters.earliestRead.withLock { $0 } == 0, "tampered CAF prefix must fall back to 0:00")
    }

    @Test func nearAPhraseEndTheReaderChecksOnceBeforeTheNextRegularPoll() {
        let usual = Duration.milliseconds(500)
        let cases: [(Int?, Int)] = [(nil, 500), (1, 110), (1_536, 110), (1_600, 110), (1_601, 210),
                                    (3_201, 310), (4_801, 410), (6_400, 410), (6_401, 500), (9_728, 500)]
        for (count, milliseconds) in cases {
            var next = count
            let wait = CAFPrefixPrecomputer.nextCohereWait(remaining: &next, pollInterval: usual)
            #expect(wait == .milliseconds(milliseconds))
            #expect(next == nil)
            let stalled = CAFPrefixPrecomputer.nextCohereWait(remaining: &next, pollInterval: usual)
            #expect(stalled == usual)
        }
        var soon: Int? = 1_536
        let short = CAFPrefixPrecomputer.nextCohereWait(remaining: &soon, pollInterval: .milliseconds(50))
        #expect(short == .milliseconds(50))
        #expect(soon == nil)
    }

    @Test func growingCAFCrossesWholeSecondBoundaryFrom095SecondsWithoutStalling() async throws {
        // Pure boundary math: at cursor = 0.95 s (45_600), only 0.05 s (2_400) remains to the 1.0 s boundary.
        #expect(CAFPrefixPrecomputer.cohereReadCount(cursor: 45_600, safe: 50_000, rate: 48_000) == 2_400)
        #expect(CAFPrefixPrecomputer.cohereReadCount(cursor: 45_600, safe: 47_999, rate: 48_000) == 0)
        #expect(CAFPrefixPrecomputer.cohereReadCount(cursor: 45_600, safe: 48_000, rate: 48_000) == 2_400)

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-095-stall-\(UUID().uuidString)")
        let modelsRoot = tmp.appendingPathComponent("models", isDirectory: true)
        let noteID = UUID()
        let noteDir = tmp.appendingPathComponent("notes/\(noteID.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: noteDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let verifier = try Self.installModels(in: modelsRoot)
        let checkpoints = CheckpointFiles(noteDirectory: { id in tmp.appendingPathComponent("notes/\(id.uuidString)", isDirectory: true) })
        let captureURL = noteDir.appendingPathComponent("capture.caf")

        // 5 s recording with a voiced phrase 0.2s..1.4s followed by silence so it closes after crossing 1.0 s.
        let fullPCM = Self.synthPCM48k(seconds: 5, voicedRanges: [0.2..<1.4])
        // Initial CAF has 0.95 s + 0.10 s safetyMargin = 1.05 s of PCM -> safe = 45_600 (0.95 s).
        let initialFrames = 45_600 + 4_800
        try Self.writeCAF(to: captureURL, pcm: Data(fullPCM.prefix(initialFrames * 2)), finalized: false)

        let (initialReadStream, initialReadCont) = AsyncStream<Void>.makeStream()
        let signaledInitial = Mutex(false)
        let (liveWordsStream, liveWordsCont) = AsyncStream<[DraftWord]>.makeStream()

        // 0.95 s at 48 kHz -> ~15_184 samples at 16 kHz -> 29 VAD frames of 512 samples.
        let transcriber = Self.makeTranscriber(
            root: modelsRoot, verifier: verifier,
            onVADFrame: { count in
                if count >= 29 {
                    let shouldSignal = signaledInitial.withLock { done -> Bool in
                        if done { return false }
                        done = true
                        return true
                    }
                    if shouldSignal { initialReadCont.yield(); initialReadCont.finish() }
                }
            }
        )
        let precomputer = Self.makePrecomputer(
            checkpoints: checkpoints,
            transcriber: transcriber,
            onLiveWords: { _, words, _ in
                if !words.isEmpty {
                    liveWordsCont.yield(words)
                    liveWordsCont.finish()
                }
            }
        )

        precomputer.start(noteID: noteID, captureURL: captureURL)
        // Wait until followCohere has consumed the initial 0.95 s (cursor == 45_600).
        for await _ in initialReadStream { break }

        // Append the rest of the 5 s recording (crossing 1.0 s from 0.95 s!) and wake the precomputer.
        let handle = try FileHandle(forUpdating: captureURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: fullPCM.dropFirst(initialFrames * 2))
        try handle.close()
        precomputer.wake()

        var receivedWords: [DraftWord] = []
        for await words in liveWordsStream {
            receivedWords = words
            break
        }
        await precomputer.stop(noteID: noteID)

        #expect(!receivedWords.isEmpty, "live Cohere must cross the 1.0 s boundary from 0.95 s without stalling")
        let cursorURL = try #require(checkpoints.cohereCursorURL(for: noteID))
        let saved = try #require(CohereCursorCheckpoint.load(from: cursorURL))
        #expect(saved.sourceFrame >= 48_000, "cursor must advance past 1.0 s")
        #expect(saved.closedSpanCount == 1)
    }

    @Test func backendChangeFallbackUsesLoadedDecoderMemoryThreshold() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-backend-mem-\(UUID().uuidString)")
        let modelsRoot = tmp.appendingPathComponent("models", isDirectory: true)
        let noteID = UUID()
        let noteDir = tmp.appendingPathComponent("notes/\(noteID.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: noteDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let verifier = try Self.installModels(in: modelsRoot)
        let checkpoints = CheckpointFiles(noteDirectory: { id in tmp.appendingPathComponent("notes/\(id.uuidString)", isDirectory: true) })
        let captureURL = noteDir.appendingPathComponent("capture.caf")

        let fullPCM = Self.synthPCM48k(seconds: 8, voicedRanges: [0.2..<1.4, 4.2..<5.6])
        try Self.writeCAF(to: captureURL, pcm: Data(fullPCM.prefix(4 * 48_000 * 2)), finalized: false)

        // 1. Precompute under Metal so cache holds `backend=metal` for span 1 and cursor is at 3.0 s.
        let liveTranscriber = Self.makeTranscriber(root: modelsRoot, verifier: verifier, backend: "metal", preferMetal: true)
        await Self.makePrecomputer(checkpoints: checkpoints, transcriber: liveTranscriber)
            .runOnce(noteID: noteID, captureURL: captureURL)

        try Self.writeCAF(to: captureURL, pcm: fullPCM, finalized: true)

        // 2. Stop with preferMetal=true, but native loader falls back to CPU (triggering BackendChanged)
        // AND available memory drops to 400 MiB (between 256 MiB loaded floor and 750 MiB unloaded floor).
        let decoderLoaded = Mutex(false)
        let stopCounters = Counters()
        let stopTranscriber = Self.makeTranscriber(
            root: modelsRoot, verifier: verifier,
            counters: stopCounters,
            backend: "cpu",
            preferMetal: true,
            availableMemory: {
                decoderLoaded.withLock { $0 } ? (400 << 20) : (1024 << 20)
            },
            onMakeDecoder: {
                decoderLoaded.withLock { $0 = true }
            }
        )
        let stopResult = try await stopTranscriber.transcribe(
            TranscriptionRequest(url: captureURL, language: "", allowDownload: false),
            events: { _ in }
        )

        // 3. Cold reference run under CPU must match identically.
        let coldDir = tmp.appendingPathComponent("cold", isDirectory: true)
        try FileManager.default.createDirectory(at: coldDir, withIntermediateDirectories: true)
        let coldURL = coldDir.appendingPathComponent("capture.caf")
        try Self.writeCAF(to: coldURL, pcm: fullPCM, finalized: true)
        let coldTranscriber = Self.makeTranscriber(root: modelsRoot, verifier: verifier, backend: "cpu", preferMetal: false)
        let coldResult = try await coldTranscriber.transcribe(
            TranscriptionRequest(url: coldURL, language: "", allowDownload: false),
            events: { _ in }
        )

        #expect(decoderLoaded.withLock { $0 } == true)
        #expect(stopCounters.earliestRead.withLock { $0 } == 0, "BackendChanged must fall back to 0:00 scan")
        #expect(stopResult.segments.map(\.text) == coldResult.segments.map(\.text))
        #expect(stopResult.segments.flatMap(\.words).map(\.text) == coldResult.segments.flatMap(\.words).map(\.text))
    }

    @Test func closedSpanPersistenceScalesLinearlyAndNeverHitsCursorSizeLimit() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-span-scale-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let zeroVAD = Self.makeZeroVADState()
        let resampler = try WhistleResampler(rate: 48_000)
        let hash = String(repeating: "a", count: 64)

        func runScale(count: Int, name: String) throws -> (spanLogBytes: UInt64, cursorPlistBytes: Int, loadedCount: Int) {
            let dir = tmp.appendingPathComponent(name, isDirectory: true)
            let work = dir.appendingPathComponent("work", isDirectory: true)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let spansURL = work.appendingPathComponent(CohereClosedSpanLog.filename)
            let cursorURL = work.appendingPathComponent(CohereCursorCheckpoint.filename)
            let log = CohereClosedSpanLog(fileURL: spansURL)

            for i in 0..<count {
                let start = i * 32_000
                let span = CohereCursorCheckpoint.ClosedSpan(
                    startSample: start,
                    endSample: start + 16_000,
                    reason: "silence",
                    pcmSha256: hash
                )
                #expect(log.append([span]))
            }
            let committedBytes = try #require(log.byteLength(forCount: count))
            let cp = CohereCursorCheckpoint(
                version: CohereCursorCheckpoint.currentVersion,
                source: "capture.caf",
                sourceSampleRateHz: 48_000,
                sourceFrame: 48_000,
                committedFrames: 48_000,
                prefixSha256: hash,
                vadModelIdentity: "test",
                processedSamples: count * 32_000,
                gate: WhistleSpeechGate(),
                fir: resampler.state,
                vad: zeroVAD,
                retainedBase: count * 32_000,
                retainedPCM: Data(),
                closedSpanCount: count,
                closedSpansByteLength: committedBytes
            )
            let plistBytes = try cp.save(to: cursorURL)
            let loaded = try #require(CohereClosedSpanLog.readPrefix(from: spansURL, count: count, byteLength: committedBytes))
            return (log.totalBytesWritten, plistBytes, loaded.count)
        }

        let small = try runScale(count: 500, name: "n500")
        let double = try runScale(count: 1_000, name: "n1000")
        let large = try runScale(count: 10_000, name: "n10000")

        // Cumulative span serialization scales linearly (2N vs N <= 2.2x), never quadratically.
        let ratio = Double(double.spanLogBytes) / Double(small.spanLogBytes)
        #expect(ratio < 2.2, "span log writes must scale linearly (ratio=\(ratio))")

        // Cursor plist stays strictly O(1) bounded regardless of span count (even at 10,000 spans!).
        #expect(large.cursorPlistBytes < 16_384)
        #expect(abs(large.cursorPlistBytes - small.cursorPlistBytes) <= 16)
        #expect(large.loadedCount == 10_000)
    }

    @Test func malformedOversizedClosedSpanCountFallsBackSafelyToZeroScan() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-bad-count-\(UUID().uuidString)")
        let modelsRoot = tmp.appendingPathComponent("models", isDirectory: true)
        let noteID = UUID()
        let noteDir = tmp.appendingPathComponent("notes/\(noteID.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: noteDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let verifier = try Self.installModels(in: modelsRoot)
        let checkpoints = CheckpointFiles(noteDirectory: { id in tmp.appendingPathComponent("notes/\(id.uuidString)", isDirectory: true) })
        let captureURL = noteDir.appendingPathComponent("capture.caf")

        let fullPCM = Self.synthPCM48k(seconds: 6, voicedRanges: [0.2..<1.4, 3.8..<4.8])
        try Self.writeCAF(to: captureURL, pcm: Data(fullPCM.prefix(4 * 48_000 * 2)), finalized: false)

        let liveTranscriber = Self.makeTranscriber(root: modelsRoot, verifier: verifier)
        await Self.makePrecomputer(checkpoints: checkpoints, transcriber: liveTranscriber)
            .runOnce(noteID: noteID, captureURL: captureURL)

        let cursorURL = try #require(checkpoints.cohereCursorURL(for: noteID))
        let spansURL = try #require(checkpoints.cohereSpansURL(for: noteID))
        let validCursor = try #require(CohereCursorCheckpoint.load(from: cursorURL))

        // Direct unit check: oversized count against tiny valid sidecar must return nil without crashing/OOMing.
        #expect(CohereClosedSpanLog.readPrefix(
            from: spansURL, count: Int.max, byteLength: validCursor.closedSpansByteLength
        ) == nil)
        #expect(CohereClosedSpanLog.readPrefix(
            from: spansURL, count: 1_000_000_000, byteLength: validCursor.closedSpansByteLength
        ) == nil)

        // Overwrite cohere-cursor.plist with a corrupt oversized closedSpanCount while keeping a tiny valid sidecar.
        let corruptCursor = CohereCursorCheckpoint(
            version: validCursor.version,
            source: validCursor.source,
            sourceSampleRateHz: validCursor.sourceSampleRateHz,
            sourceFrame: validCursor.sourceFrame,
            committedFrames: validCursor.committedFrames,
            prefixSha256: validCursor.prefixSha256,
            vadModelIdentity: validCursor.vadModelIdentity,
            processedSamples: validCursor.processedSamples,
            gate: validCursor.gate,
            fir: validCursor.fir,
            vad: validCursor.vad,
            retainedBase: validCursor.retainedBase,
            retainedPCM: validCursor.retainedPCM,
            closedSpanCount: Int.max,
            closedSpansByteLength: validCursor.closedSpansByteLength
        )
        try corruptCursor.save(to: cursorURL)

        try Self.writeCAF(to: captureURL, pcm: fullPCM, finalized: true)

        let counters = Counters()
        let transcriber = Self.makeTranscriber(root: modelsRoot, verifier: verifier, counters: counters)
        let result = try await transcriber.transcribe(
            TranscriptionRequest(url: captureURL, language: "", allowDownload: false),
            events: { _ in }
        )
        #expect(counters.earliestRead.withLock { $0 } == 0, "corrupt oversized closedSpanCount must fall back to 0:00 scan")
        #expect(result.segments.flatMap(\.words).count == 4)
    }

    @Test func pressureResumeWithMissingCachedSpanRestartsFromZeroAndPreservesLiveCaptions() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-live-replay-\(UUID().uuidString)")
        let modelsRoot = tmp.appendingPathComponent("models", isDirectory: true)
        let noteID = UUID()
        let noteDir = tmp.appendingPathComponent("notes/\(noteID.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: noteDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let verifier = try Self.installModels(in: modelsRoot)
        let checkpoints = CheckpointFiles(noteDirectory: { id in tmp.appendingPathComponent("notes/\(id.uuidString)", isDirectory: true) })
        let captureURL = noteDir.appendingPathComponent("capture.caf")

        let fullPCM = Self.synthPCM48k(seconds: 8, voicedRanges: [0.2..<1.4, 4.2..<5.6])
        try Self.writeCAF(to: captureURL, pcm: Data(fullPCM.prefix(4 * 48_000 * 2)), finalized: false)

        // 1. Initial recording pass persists span 1 in cursor + span log + raw cache.
        let pass1Words = Mutex<[DraftWord]>([])
        let pass1Transcriber = Self.makeTranscriber(root: modelsRoot, verifier: verifier)
        await Self.makePrecomputer(
            checkpoints: checkpoints,
            transcriber: pass1Transcriber,
            onLiveWords: { _, words, _ in pass1Words.withLock { $0 = words } }
        ).runOnce(noteID: noteID, captureURL: captureURL)
        let firstSpanWords = pass1Words.withLock { $0 }
        #expect(firstSpanWords.count == 2)

        // 2. Simulate a missing cached span (e.g. partial decode or evicted cache) while cursor stays on disk,
        // then grow the CAF with span 2 and resume live precomputation (e.g. after thermal/pressure yield).
        let cacheURL = try #require(checkpoints.cohereCacheURL(for: noteID))
        try FileManager.default.removeItem(at: cacheURL)
        try Self.writeCAF(to: captureURL, pcm: fullPCM, finalized: false)

        let pass2Counters = Counters()
        let pass2Words = Mutex<[DraftWord]>([])
        let pass2Transcriber = Self.makeTranscriber(root: modelsRoot, verifier: verifier, counters: pass2Counters)
        await Self.makePrecomputer(
            checkpoints: checkpoints,
            transcriber: pass2Transcriber,
            onLiveWords: { _, words, _ in pass2Words.withLock { $0 = words } }
        ).runOnce(noteID: noteID, captureURL: captureURL)

        // Pass 2 must reject the unreplayable live cursor, restart from 0:00, decode both spans,
        // and publish all captions (preserving span 1's words plus span 2's words).
        #expect(pass2Counters.decode.withLock { $0 } == 2, "must restart from 0:00 when prefix captions cannot be replayed")
        let resumedWords = pass2Words.withLock { $0 }
        #expect(resumedWords.count == 4)
        #expect(Array(resumedWords.prefix(2).map(\.text)) == firstSpanWords.map(\.text))
        let cursorURL = try #require(checkpoints.cohereCursorURL(for: noteID))
        let updatedCursor = try #require(CohereCursorCheckpoint.load(from: cursorURL))
        #expect(updatedCursor.closedSpanCount == 2)
    }

    @Test func pressureResumeWithIncompatibleVADRestartsFromZeroAndProducesLiveCaptions() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-live-vad-mismatch-\(UUID().uuidString)")
        let modelsRoot = tmp.appendingPathComponent("models", isDirectory: true)
        let noteID = UUID()
        let noteDir = tmp.appendingPathComponent("notes/\(noteID.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: noteDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let verifier = try Self.installModels(in: modelsRoot)
        let checkpoints = CheckpointFiles(noteDirectory: { id in tmp.appendingPathComponent("notes/\(id.uuidString)", isDirectory: true) })
        let captureURL = noteDir.appendingPathComponent("capture.caf")

        let fullPCM = Self.synthPCM48k(seconds: 8, voicedRanges: [0.2..<1.4, 4.2..<5.6])
        try Self.writeCAF(to: captureURL, pcm: Data(fullPCM.prefix(4 * 48_000 * 2)), finalized: false)

        // 1. Initial recording pass persists cursor under "test-silero-v6.3" with span 1 cached.
        let pass1Transcriber = Self.makeTranscriber(root: modelsRoot, verifier: verifier, vadIdentity: "test-silero-v6.3")
        await Self.makePrecomputer(checkpoints: checkpoints, transcriber: pass1Transcriber)
            .runOnce(noteID: noteID, captureURL: captureURL)

        // 2. Grow CAF with span 2 and resume live precomputation with an incompatible VAD identity.
        // Live precomputation must validate restoration before accepting the cursor, restart cleanly from 0:00,
        // and still produce live captions for all spans rather than terminating with unusableEngine.
        try Self.writeCAF(to: captureURL, pcm: fullPCM, finalized: false)
        let pass2Words = Mutex<[DraftWord]>([])
        let pass2Transcriber = Self.makeTranscriber(root: modelsRoot, verifier: verifier, vadIdentity: "different-silero-v7")
        await Self.makePrecomputer(
            checkpoints: checkpoints,
            transcriber: pass2Transcriber,
            onLiveWords: { _, words, _ in pass2Words.withLock { $0 = words } }
        ).runOnce(noteID: noteID, captureURL: captureURL)

        let resumedWords = pass2Words.withLock { $0 }
        #expect(resumedWords.count == 4, "must restart from 0:00 on VAD mismatch and still emit live captions for all spans")
        let cursorURL = try #require(checkpoints.cohereCursorURL(for: noteID))
        let updatedCursor = try #require(CohereCursorCheckpoint.load(from: cursorURL))
        #expect(updatedCursor.vadModelIdentity == "different-silero-v7")
        #expect(updatedCursor.closedSpanCount == 2)
    }

    @Test func aRecordingFollowedAlmostToItsEndLeavesNoTimeBesideItsWords() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("beside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("capture.caf")
        func transcriber(gpu: Bool = true, preferMetal: Bool = true) -> CohereTranscriber {
            CohereTranscriber(models: .init(root: folder), runtime: CohereSpeechRuntime(
                makeDecoder: { _ in throw JobFailure.model }, makeDetector: { _ in throw JobFailure.model }, usesGPU: { gpu }
            ), preferMetal: preferMetal)
        }
        #expect(await transcriber().leavesProcessorFree(url: url, durationMs: 100_000))
        #expect(await !transcriber(gpu: false).leavesProcessorFree(url: url, durationMs: 100_000))
        #expect(await !transcriber(preferMetal: false).leavesProcessorFree(url: url, durationMs: 100_000))

        let rate = CohereFinal.rate
        // The last three are damaged: negative, past the end of the recording, and too large to turn into a time.
        let cases = [(75 * rate, true), (76 * rate, false), (100 * rate, false), (101 * rate, false),
                     (-1, true), (102 * rate, true), (Int.max, true)]
        for (followedSamples, expected) in cases {
            try CohereCursorCheckpoint(
                version: CohereCursorCheckpoint.currentVersion, source: "capture.caf", sourceSampleRateHz: 48_000,
                sourceFrame: 48_000, committedFrames: 48_000,
                prefixSha256: String(repeating: "a", count: 64), vadModelIdentity: "test",
                processedSamples: followedSamples, gate: WhistleSpeechGate(),
                fir: try WhistleResampler(rate: 48_000).state, vad: Self.makeZeroVADState(),
                retainedBase: followedSamples, retainedPCM: Data(), closedSpanCount: 0,
                closedSpansByteLength: 0
            ).save(to: CohereCursorCheckpoint.defaultURL(forAudioURL: url))
            #expect(await transcriber().leavesProcessorFree(url: url, durationMs: 100_000) == expected, "\(followedSamples)")
        }
    }

    @Test func sharedValidatorEnforcesBackendEligibilityVADIdentityAndSampleCount() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-shared-validator-\(UUID().uuidString)")
        let modelsRoot = tmp.appendingPathComponent("models", isDirectory: true)
        let noteID = UUID()
        let noteDir = tmp.appendingPathComponent("notes/\(noteID.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: noteDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let verifier = try Self.installModels(in: modelsRoot)
        let checkpoints = CheckpointFiles(noteDirectory: { id in tmp.appendingPathComponent("notes/\(id.uuidString)", isDirectory: true) })
        let captureURL = noteDir.appendingPathComponent("capture.caf")

        let fullPCM = Self.synthPCM48k(seconds: 4, voicedRanges: [0.2..<1.4])
        try Self.writeCAF(to: captureURL, pcm: fullPCM, finalized: false)

        let cpuTranscriber = Self.makeTranscriber(
            root: modelsRoot,
            verifier: verifier,
            vadIdentity: "test-silero-v6.3",
            backend: "cpu",
            preferMetal: false
        )
        await Self.makePrecomputer(checkpoints: checkpoints, transcriber: cpuTranscriber)
            .runOnce(noteID: noteID, captureURL: captureURL)

        let cursorURL = try #require(checkpoints.cohereCursorURL(for: noteID))
        let spansURL = try #require(checkpoints.cohereSpansURL(for: noteID))
        let rawCache = cpuTranscriber.rawCache(forAudioURL: captureURL)
        let zeroState = Self.makeZeroVADState()
        let matchingVAD = CohereVADHandle(
            identity: "test-silero-v6.3",
            probability: { _ in 0 },
            state: { zeroState },
            restore: { _ in }
        )

        // Matching CPU preference and VAD identity validates cleanly.
        let valid = try CohereCursorCheckpoint.validateResume(
            cursorURL: cursorURL,
            spansURL: spansURL,
            audioURL: captureURL,
            rawCache: rawCache,
            preferMetal: false,
            makeVADHandle: { matchingVAD }
        )
        let validated = try #require(valid)
        #expect(validated.closedSpans.count == 1)
        #expect(validated.cachedEntries.count == 1)
        #expect(validated.verifiedIdentity?.hasSuffix(";backend=cpu") == true)

        // Metal-preferred run must reject a CPU-only cached identity.
        let metalRejected = try CohereCursorCheckpoint.validateResume(
            cursorURL: cursorURL,
            spansURL: spansURL,
            audioURL: captureURL,
            rawCache: rawCache,
            preferMetal: true,
            makeVADHandle: { matchingVAD }
        )
        #expect(metalRejected == nil, "preferMetal=true must reject CPU-only cached backend")

        // Mismatched VAD identity must be rejected.
        let wrongVAD = CohereVADHandle(
            identity: "other-silero-v7",
            probability: { _ in 0 },
            state: { zeroState },
            restore: { _ in }
        )
        let vadRejected = try CohereCursorCheckpoint.validateResume(
            cursorURL: cursorURL,
            spansURL: spansURL,
            audioURL: captureURL,
            rawCache: rawCache,
            preferMetal: false,
            makeVADHandle: { wrongVAD }
        )
        #expect(vadRejected == nil, "mismatched VAD identity must be rejected")

        // Stateless VAD handle (restore == nil) must be rejected.
        let statelessRejected = try CohereCursorCheckpoint.validateResume(
            cursorURL: cursorURL,
            spansURL: spansURL,
            audioURL: captureURL,
            rawCache: rawCache,
            preferMetal: false,
            makeVADHandle: { .stateless(probability: { _ in 0 }) }
        )
        #expect(statelessRejected == nil, "stateless VAD handle without restore must be rejected")

        // Mismatched processedSamples vs expected resampler output count must be rejected.
        let badSampleCount = CohereCursorCheckpoint(
            version: validated.cursor.version,
            source: validated.cursor.source,
            sourceSampleRateHz: validated.cursor.sourceSampleRateHz,
            sourceFrame: validated.cursor.sourceFrame,
            committedFrames: validated.cursor.committedFrames,
            prefixSha256: validated.cursor.prefixSha256,
            vadModelIdentity: validated.cursor.vadModelIdentity,
            processedSamples: validated.cursor.processedSamples + 1,
            gate: validated.cursor.gate,
            fir: validated.cursor.fir,
            vad: validated.cursor.vad,
            retainedBase: validated.cursor.retainedBase,
            retainedPCM: validated.cursor.retainedPCM,
            closedSpanCount: validated.cursor.closedSpanCount,
            closedSpansByteLength: validated.cursor.closedSpansByteLength
        )
        try badSampleCount.save(to: cursorURL)
        let sampleCountRejected = try CohereCursorCheckpoint.validateResume(
            cursorURL: cursorURL,
            spansURL: spansURL,
            audioURL: captureURL,
            rawCache: rawCache,
            preferMetal: false,
            makeVADHandle: { matchingVAD }
        )
        #expect(sampleCountRejected == nil, "mismatched processedSamples must be rejected")
    }

    @Test func pressureResumeRejectsIneligibleCPUCacheWhenMetalIsPreferred() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-live-backend-mismatch-\(UUID().uuidString)")
        let modelsRoot = tmp.appendingPathComponent("models", isDirectory: true)
        let noteID = UUID()
        let noteDir = tmp.appendingPathComponent("notes/\(noteID.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: noteDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let verifier = try Self.installModels(in: modelsRoot)
        let checkpoints = CheckpointFiles(noteDirectory: { id in tmp.appendingPathComponent("notes/\(id.uuidString)", isDirectory: true) })
        let captureURL = noteDir.appendingPathComponent("capture.caf")

        let fullPCM = Self.synthPCM48k(seconds: 8, voicedRanges: [0.2..<1.4, 4.2..<5.6])
        try Self.writeCAF(to: captureURL, pcm: Data(fullPCM.prefix(4 * 48_000 * 2)), finalized: false)

        // 1. Pass 1 writes span 1 under CPU backend.
        let cpuTranscriber = Self.makeTranscriber(
            root: modelsRoot,
            verifier: verifier,
            backend: "cpu",
            preferMetal: false
        )
        await Self.makePrecomputer(checkpoints: checkpoints, transcriber: cpuTranscriber)
            .runOnce(noteID: noteID, captureURL: captureURL)

        // 2. Grow CAF and resume with Metal preferred: precomputer must reject the CPU-only cache
        // via the shared validator and restart from 0:00, decoding both spans on Metal.
        try Self.writeCAF(to: captureURL, pcm: fullPCM, finalized: false)
        let metalCounters = Counters()
        let metalWords = Mutex<[DraftWord]>([])
        let metalTranscriber = Self.makeTranscriber(
            root: modelsRoot,
            verifier: verifier,
            counters: metalCounters,
            backend: "metal",
            preferMetal: true
        )
        await Self.makePrecomputer(
            checkpoints: checkpoints,
            transcriber: metalTranscriber,
            onLiveWords: { _, words, _ in metalWords.withLock { $0 = words } }
        ).runOnce(noteID: noteID, captureURL: captureURL)

        #expect(metalCounters.decode.withLock { $0 } == 2, "Metal-preferred live resume must not accept stale CPU-only cache")
        #expect(metalWords.withLock { $0 }.count == 4)
    }
}
