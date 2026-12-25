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
        preferMetal: Bool = true
    ) -> CohereTranscriber {
        let zeroState = makeZeroVADState()
        let runtime = CohereSpeechRuntime(
            makeDecoder: { _ in
                DeterministicDecoder(backend: backend) { _ in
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
                        counters.vad.withLock { $0 += 1 }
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
            availableMemory: { 2 << 30 },
            physicalCores: { 4 },
            preferMetal: preferMetal,
            thread: .speech
        )
    }

    private static func makePrecomputer(
        checkpoints: CheckpointFiles,
        transcriber: CohereTranscriber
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
            whistleCheckpointIntervalSeconds: 1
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
        let fullPCM = Self.synthPCM48k(seconds: 7, voicedRanges: [0.2..<1.4, 4.2..<5.6])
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
        #expect(savedCursor.closedSpans.count == 1)
        #expect(precomputer.hasPrecomputeCheckpoint(for: noteID))

        // 2. Finalize capture.caf with the full 7 seconds (prefix untouched + 3 seconds of new tail).
        try Self.writeCAF(to: captureURL, pcm: fullPCM, finalized: true)

        // 3. Warm Stop-time transcription: must seek directly to 3.0 s, never read frame 0, and only decode span 2.
        let warmCounters = Counters()
        let warmTranscriber = Self.makeTranscriber(root: modelsRoot, verifier: verifier, counters: warmCounters)
        let warmResult = try await warmTranscriber.transcribe(
            TranscriptionRequest(url: captureURL, language: "", allowDownload: false),
            events: { _ in }
        )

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
}
