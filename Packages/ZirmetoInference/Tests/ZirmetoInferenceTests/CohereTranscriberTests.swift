import AVFoundation
import Foundation
import Synchronization
import Testing
import ZirmetoAudio
import ZirmetoCore
import ZirmetoEngine
import ZirmetoEngineTesting
@testable import ZirmetoInference
import ZirmetoNotebook
import ZirmetoWhistle

@Suite struct CohereTranscriberTests {
    final class FakeCohereDecoder: CohereDecoding, @unchecked Sendable {
        let selectedBackend: String
        let receivedThreads: Int32
        let receivedLanguage: String?
        let decodeLanguages = Mutex<[String?]>([])
        let calls = Mutex(0)
        private let handler: @Sendable ([Float]) throws -> CohereRecognizedWords

        init(config: CohereConfig, result: CohereRecognizedWords) {
            self.selectedBackend = "cpu"
            self.receivedThreads = config.numThreads
            self.receivedLanguage = config.language
            self.handler = { _ in result }
        }

        init(config: CohereConfig, backend: String = "cpu", handler: @escaping @Sendable ([Float]) throws -> CohereRecognizedWords) {
            self.selectedBackend = backend
            self.receivedThreads = config.numThreads
            self.receivedLanguage = config.language
            self.handler = handler
        }

        func decode(_ samples: [Float], language: String?) throws -> CohereRecognizedWords {
            calls.withLock { $0 += 1 }
            decodeLanguages.withLock { $0.append(language) }
            return try handler(samples)
        }
    }

    final class FakeDetector: SpeechDetecting, @unchecked Sendable {
        func reset() {}
        func acceptWaveform(_ window: [Float]) {}
        func empty() -> Bool { true }
        func front() -> SpeechFeed.Segment { SpeechFeed.Segment(0, []) }
        func pop() {}
        func flush() {}
    }

    private func writeWav(to url: URL, seconds: Int, amplitude: Float = 0.25) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let frames = AVAudioFrameCount(seconds * 16_000)
        let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buf.frameLength = frames
        let ch = buf.floatChannelData![0]
        for i in 0..<Int(frames) { ch[i] = amplitude * sin(2 * Float.pi * 440 * Float(i) / 16_000) }
        try file.write(from: buf)
    }

    private func installFakeCohereModel(in dir: URL, hashMatches: Bool = true) throws -> ModelVerifier {
        let modelDir = ModelCatalog.cohereNano.directory(in: dir)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        let gguf = modelDir.appendingPathComponent(ModelCatalog.cohereNanoModel.name)
        FileManager.default.createFile(atPath: gguf.path, contents: nil)
        let fh = try FileHandle(forWritingTo: gguf)
        try fh.truncate(atOffset: UInt64(ModelCatalog.cohereNanoModel.size))
        try fh.close()
        try Data("notice\n".utf8).write(to: modelDir.appendingPathComponent(ModelDescriptor.noticeFile))

        let hash = hashMatches ? ModelCatalog.cohereNanoModel.sha256 : String(repeating: "0", count: 64)
        let verifier = ModelVerifier { _, _, _ in hash }
        if hashMatches {
            verifier.markVerified(ModelCatalog.cohereNano, in: dir)
        }
        return verifier
    }

    /// Produces a deterministic 16 kHz PCM buffer whose 512-sample frames carry voiced regions at `voicedRanges`.
    private func makeTwoSpanPCM() -> ([Float], @Sendable () -> ([Float]) -> Float) {
        // Total 5.6 seconds (89,600 samples = 175 * 512):
        // Span 1 voiced: frames 2..20 (samples 1024..10240), followed by 20 quiet frames (~640ms silence >= 9600 samples)
        // Span 2 voiced: frames 55..85 (samples 28160..43520), followed by quiet frames to end.
        // Gap between span 1 end and span 2 start is <= 24000 samples (1.5s), and both spans are <= 64000 samples (4s).
        let total = 175 * 512
        var pcm = [Float](repeating: 0, count: total)
        for frame in 2..<20 {
            let start = frame * 512
            for i in 0..<512 { pcm[start + i] = 0.25 }
        }
        for frame in 55..<85 {
            let start = frame * 512
            for i in 0..<512 { pcm[start + i] = 0.50 }
        }
        let makeVAD: @Sendable () -> ([Float]) -> Float = {
            return { frame in
                let peak = frame.reduce(Float(0)) { max($0, abs($1)) }
                return peak > 0.1 ? 0.95 : 0.01
            }
        }
        return (pcm, makeVAD)
    }

    @Test func cohereTranscriberEmitsTenMillisecondWordsCapsThreadsAndForcesNullLanguage() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let verifier = try installFakeCohereModel(in: dir)
        let wav = dir.appendingPathComponent("sample.wav")
        try writeWav(to: wav, seconds: 2, amplitude: 0.25)

        let capturedThreads = Mutex<Int32>(0)
        let capturedConfigLang = Mutex<String?>("sentinel")
        let capturedDecodeLang = Mutex<String?>("sentinel")
        let runtime = CohereSpeechRuntime(
            makeDecoder: { config in
                capturedThreads.withLock { $0 = config.numThreads }
                capturedConfigLang.withLock { $0 = config.language }
                let dec = FakeCohereDecoder(config: config, result: CohereRecognizedWords(
                    text: "Buongiorno a tutti oggi parliamo della nostra prossima riunione.",
                    words: [
                        CohereRawWord(text: "Buongiorno", startMs: 100, endMs: 420),
                        CohereRawWord(text: "a", startMs: 450, endMs: 520),
                        CohereRawWord(text: "tutti", startMs: 550, endMs: 890),
                        CohereRawWord(text: "oggi", startMs: 910, endMs: 1120),
                        CohereRawWord(text: "parliamo", startMs: 1150, endMs: 1490),
                        CohereRawWord(text: "della", startMs: 1510, endMs: 1680),
                        CohereRawWord(text: "nostra", startMs: 1700, endMs: 1900),
                    ]
                ))
                return dec
            },
            makeDetector: { _ in FakeDetector() }
        )

        let transcriber = CohereTranscriber(
            models: .init(root: dir, verifier: verifier),
            runtime: runtime,
            availableMemory: { 2 << 30 },
            physicalCores: { 8 }
        )
        // Even if caller supplies a language hint ("en-US"), contract §3 forbids passing it to ASR.
        let request = TranscriptionRequest(url: wav, language: "en-US", resume: nil, allowDownload: false, speakers: nil)
        let result = try await transcriber.transcribe(request) { _ in }

        #expect(capturedThreads.withLock { $0 } == 4)
        #expect(capturedConfigLang.withLock { $0 } == nil)
        _ = capturedDecodeLang
        #expect(result.recognitionProfile == CohereFinalProfile.vadFinalV1.rawValue)
        #expect(result.reportedLanguage == "it")

        let words: [TimedWord] = result.segments.flatMap(\.words)
        #expect(words.map(\.text) == ["Buongiorno", "a", "tutti", "oggi", "parliamo", "della", "nostra"])
        #expect(words.map { Int(($0.start * 1000).rounded()) } == [100, 450, 550, 910, 1150, 1510, 1700])
        #expect(words.map { Int(($0.end * 1000).rounded()) } == [420, 520, 890, 1120, 1490, 1680, 1900])
    }

    @Test func incompleteMetalPassageRetriesOnCPUWithoutPopulatingTheMetalCache() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-retry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let verifier = try installFakeCohereModel(in: dir)
        let wav = dir.appendingPathComponent("sample.wav")
        try writeWav(to: wav, seconds: 2)
        let calls = Mutex<[Bool]>([])
        let first = Mutex<[Float]>([])
        let runtime = CohereSpeechRuntime(makeDecoder: { config in
            calls.withLock { $0.append(config.preferMetal) }
            return FakeCohereDecoder(config: config, backend: config.preferMetal ? "mtl0" : "cpu") { samples in
                if config.preferMetal {
                    first.withLock { $0 = samples }
                    return CohereRecognizedWords(text: "repeated", words: [], partial: true)
                }
                #expect(samples == first.withLock { $0 })
                #expect(config.numThreads == 4)
                #expect(config.language == nil)
                return CohereRecognizedWords(
                    text: "Recovered", words: [CohereRawWord(text: "Recovered", startMs: 120, endMs: 480)]
                )
            }
        }, makeDetector: { _ in FakeDetector() })
        let transcriber = CohereTranscriber(
            models: .init(root: dir, verifier: verifier), runtime: runtime, rawCache: CohereRawCache(),
            availableMemory: { 2 << 30 }, physicalCores: { 8 }
        )
        let request = TranscriptionRequest(url: wav, language: "en-US", resume: nil, allowDownload: false, speakers: nil)
        for _ in 0..<2 {
            let result = try await transcriber.transcribe(request) { _ in }
            let words: [TimedWord] = result.segments.flatMap(\.words)
            #expect(words.map(\.text) == ["Recovered"])
            #expect(words.map { Int(($0.start * 1000).rounded()) } == [120])
        }
        #expect(calls.withLock { $0 } == [true, false, true, false])
    }

    @Test func recoveryRequiresMemoryAndACompleteTimedCPUResult() throws {
        let config = CohereConfig(CohereFiles(model: URL(fileURLWithPath: "/unused")))
        let first = CohereRecognizedWords(text: "repeated", words: [], partial: true)
        let usable = CohereRecognizedWords(text: "usable", words: [
            CohereRawWord(text: "usable", startMs: 0, endMs: 10),
        ], partial: true)
        let broken = CohereRecognizedWords(text: "broken", words: [])
        let invalid = CohereRecognizedWords(text: "invalid", words: [
            CohereRawWord(text: "invalid", startMs: 10, endMs: 0),
        ])
        var opens = 0
        var checks = 0
        let calls = Mutex<Int>(0)
        func recover(_ candidate: CohereRecognizedWords?, original: CohereRecognizedWords? = nil,
                     backend: String = "metal",
                     free: Int64? = 2 << 30, cancelAfter: Int? = nil) throws -> CohereRecognizedWords {
            checks = 0
            return try CohereTranscriber.recoverPartial(
                original ?? first, samples: [0.1], backend: backend, config: config,
                makeDecoder: { config in
                    opens += 1
                    guard let candidate else { throw JobFailure.model }
                    return FakeCohereDecoder(config: config, backend: "cpu") { _ in
                        calls.withLock { $0 += 1 }
                        return candidate
                    }
                },
                availableMemory: { free },
                checkCancellation: {
                    checks += 1
                    if checks == cancelAfter { throw CancellationError() }
                }
            )
        }
        #expect(try recover(broken, original: usable) == usable)
        for backend in ["cpu", "mtl", "mtlOther"] {
            #expect(throws: JobFailure.timings) { try recover(broken, backend: backend) }
        }
        #expect(throws: JobFailure.timings) { try recover(broken, free: nil) }
        #expect(throws: JobFailure.timings) { try recover(broken, free: CohereMemory.beforeLoadBytes - 1) }
        #expect(opens == 0)
        let overflow = CohereRecognizedWords(text: "late", words: [
            CohereRawWord(text: "late", startMs: 0, endMs: Int64.max),
        ])
        for result in [usable, broken, invalid, overflow, CohereRecognizedWords(text: "", words: [])] {
            #expect(throws: JobFailure.timings) { try recover(result) }
        }
        #expect(throws: JobFailure.timings) { try recover(nil) }
        #expect(opens == 6)
        #expect(calls.withLock { $0 } == 5)
        for check in 1...3 {
            #expect(throws: CancellationError.self) { try recover(first, cancelAfter: check) }
        }
    }

    @Test func aRetryMustStillHaveMemoryAndUseTheCPUAfterOpening() throws {
        let config = CohereConfig(CohereFiles(model: URL(fileURLWithPath: "/unused")))
        let first = CohereRecognizedWords(text: "repeated", words: [], partial: true)
        for (backend, spare) in [("mtl0", CohereMemory.beforeWindowBytes),
                                 ("cpu", CohereMemory.beforeWindowBytes - 1)] {
            var opened = false
            #expect(throws: JobFailure.timings) {
                try CohereTranscriber.recoverPartial(
                    first, samples: [0.1], backend: "mtl0", config: config,
                    makeDecoder: { config in
                        opened = true
                        #expect(!config.preferMetal)
                        return FakeCohereDecoder(config: config, backend: backend) { _ in
                            Issue.record("An ineligible decoder must never receive the audio.")
                            return first
                        }
                    },
                    availableMemory: { opened ? spare : CohereMemory.beforeLoadBytes },
                    checkCancellation: {}
                )
            }
            #expect(opened)
        }
    }

    @Test func cohereTranscriberVerifiesWeightHashNotJustFilename() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-hash-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let verifier = try installFakeCohereModel(in: dir, hashMatches: false)
        let wav = dir.appendingPathComponent("sample.wav")
        try writeWav(to: wav, seconds: 1, amplitude: 0.25)

        let runtime = CohereSpeechRuntime(
            makeDecoder: { config in FakeCohereDecoder(config: config, result: CohereRecognizedWords(text: "", words: [])) },
            makeDetector: { _ in FakeDetector() }
        )
        let transcriber = CohereTranscriber(
            models: .init(root: dir, verifier: verifier),
            runtime: runtime,
            availableMemory: { 2 << 30 },
            physicalCores: { 4 }
        )
        let request = TranscriptionRequest(url: wav, language: "", resume: nil, allowDownload: false, speakers: nil)
        await #expect(throws: TranscriptionError.failed(.modelVerify)) {
            _ = try await transcriber.transcribe(request) { _ in }
        }
    }

    @Test func cohereTranscriberRejectsLowMemory() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-mem-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let verifier = try installFakeCohereModel(in: dir)
        let wav = dir.appendingPathComponent("sample.wav")
        try writeWav(to: wav, seconds: 1, amplitude: 0.25)

        let runtime = CohereSpeechRuntime(
            makeDecoder: { config in FakeCohereDecoder(config: config, result: CohereRecognizedWords(text: "", words: [])) },
            makeDetector: { _ in FakeDetector() }
        )
        let transcriber = CohereTranscriber(
            models: .init(root: dir, verifier: verifier),
            runtime: runtime,
            availableMemory: { 200 << 20 },
            physicalCores: { 4 }
        )
        let request = TranscriptionRequest(url: wav, language: "", resume: nil, allowDownload: false, speakers: nil)
        await #expect(throws: JobFailure.memory) {
            _ = try await transcriber.transcribe(request) { _ in }
        }
    }

    @Test func pipelinePreservesOriginalVADSpansUnderCanonicalProfile() throws {
        let (pcm, makeVAD) = makeTwoSpanPCM()
        let track = CohereFinalPipeline.TrackInput(id: "t1", speaker: "source", pcm16k: pcm)

        let decoder: ([Float]) -> CohereRecognizedWords = { slice in
            // Individual spans distinguished by amplitude (0.25 vs 0.50); spans are never joined (D120).
            let peak = slice.reduce(Float(0)) { max($0, abs($1)) }
            if peak < 0.35 {
                return CohereRecognizedWords(
                    text: "Buongiorno a tutti.",
                    words: [
                        CohereRawWord(text: "Buongiorno", startMs: 100, endMs: 400),
                        CohereRawWord(text: "a", startMs: 420, endMs: 480),
                        CohereRawWord(text: "tutti.", startMs: 500, endMs: 800),
                    ]
                )
            } else {
                return CohereRecognizedWords(
                    text: "Oggi parliamo della nostra prossima riunione.",
                    words: [
                        CohereRawWord(text: "Oggi", startMs: 100, endMs: 300),
                        CohereRawWord(text: "parliamo", startMs: 320, endMs: 600),
                        CohereRawWord(text: "della", startMs: 620, endMs: 800),
                        CohereRawWord(text: "nostra", startMs: 820, endMs: 1020),
                    ]
                )
            }
        }

        // Canonical profile: cohere-vad-final-v1 (no join, 2 unchanged VAD segments, offline Italian label)
        let out = try CohereFinalPipeline.run(
            tracks: [track],
            modelIdentity: CohereTranscriber.modelIdentity,
            makeVAD: makeVAD,
            decode: decoder
        )
        #expect(out.profile == .vadFinalV1)
        #expect(out.emittedSegments.count == 2)
        #expect(out.decoderCalls == 2)
        #expect(out.language == "it")
        #expect(out.words.map(\.text) == ["Buongiorno", "a", "tutti.", "Oggi", "parliamo", "della", "nostra"])
    }

    /// About as many passages as three hours have: each one's words are handed on once, never those before it.
    @Test func eachPassageIsReportedOnceWithItsOwnWords() throws {
        let count = 2_000, length = 160
        let spans = (0..<count).map {
            CohereFinal.Span(startSample: $0 * length, endSample: ($0 + 1) * length, reason: "silence")
        }
        let track = CohereFinalPipeline.TrackInput(
            pcmCount: count * length,
            readSlice: { range in [Float](repeating: Float(range.lowerBound), count: range.count) },
            precomputedSpans: spans
        )
        let cache = CohereRawCache()
        for cached in [false, true] {
            var numbers: [Int] = [], words: [Word] = [], hits = 0
            let out = try CohereFinalPipeline.run(
                tracks: [track],
                modelIdentity: CohereTranscriber.modelIdentity,
                makeVAD: { { _ in 1 } },
                decode: { slice in
                    let text = "w\(Int(slice[0]) / length)"
                    return CohereRecognizedWords(text: text, words: [CohereRawWord(text: text, startMs: 0, endMs: 10)])
                },
                rawCache: cache,
                languageClassifier: { nil },
                onPassage: { number, placed, hit in
                    numbers.append(number)
                    words += placed
                    if hit { hits += 1 }
                }
            )
            #expect(numbers == Array(0..<count))
            #expect(words.count == count)
            #expect(words == out.words)
            #expect(hits == (cached ? count : 0))
        }
    }

    @Test func cacheEquivalenceAcrossEmptyPartialWarmStaleAndSuspendedResume() throws {
        let (pcm, makeVAD) = makeTwoSpanPCM()
        let track = CohereFinalPipeline.TrackInput(id: "t1", speaker: "source", pcm16k: pcm)

        let decoder: ([Float]) -> CohereRecognizedWords = { slice in
            let peak = slice.reduce(Float(0)) { max($0, abs($1)) }
            if peak < 0.35 {
                return CohereRecognizedWords(
                    text: "Buongiorno a tutti.",
                    words: [
                        CohereRawWord(text: "Buongiorno", startMs: 100, endMs: 400),
                        CohereRawWord(text: "a", startMs: 420, endMs: 480),
                        CohereRawWord(text: "tutti.", startMs: 500, endMs: 800),
                    ]
                )
            } else {
                return CohereRecognizedWords(
                    text: "Oggi parliamo della nostra prossima riunione.",
                    words: [
                        CohereRawWord(text: "Oggi", startMs: 100, endMs: 300),
                        CohereRawWord(text: "parliamo", startMs: 320, endMs: 600),
                        CohereRawWord(text: "della", startMs: 620, endMs: 800),
                        CohereRawWord(text: "nostra", startMs: 820, endMs: 1020),
                    ]
                )
            }
        }

        // 1. Cold (authoritative)
        let cold = try CohereFinalPipeline.run(
            tracks: [track],
            modelIdentity: CohereTranscriber.modelIdentity,
            makeVAD: makeVAD,
            decode: decoder,
            rawCache: nil
        )
        #expect(cold.decoderCalls == 2)

        // 2. Empty cache -> warms cache
        let warmCache = CohereRawCache()
        let empty = try CohereFinalPipeline.run(
            tracks: [track],
            modelIdentity: CohereTranscriber.modelIdentity,
            makeVAD: makeVAD,
            decode: decoder,
            rawCache: warmCache
        )
        #expect(empty.words == cold.words)
        #expect(empty.language == cold.language)

        // 3. Warm cache (0 decoder calls, 2 cache hits)
        let warm = try CohereFinalPipeline.run(
            tracks: [track],
            modelIdentity: CohereTranscriber.modelIdentity,
            makeVAD: makeVAD,
            decode: { _ in Issue.record("Warm cache should not call decoder"); return CohereRecognizedWords(text: "", words: []) },
            rawCache: warmCache
        )
        #expect(warm.decoderCalls == 0)
        #expect(warm.cacheHits == 2)
        #expect(warm.words == cold.words)
        #expect(warm.language == cold.language)

        // 4. Background suspension / partial cache -> resume produces identical final
        let partialCache = CohereRawCache()
        var callCount = 0
        #expect(throws: CancellationError.self) {
            _ = try CohereFinalPipeline.run(
                tracks: [track],
                modelIdentity: CohereTranscriber.modelIdentity,
                makeVAD: makeVAD,
                decode: { slice in
                    callCount += 1
                    if callCount == 2 { throw CancellationError() } // suspend after 1st decode
                    return decoder(slice)
                },
                rawCache: partialCache
            )
        }
        let resumed = try CohereFinalPipeline.run(
            tracks: [track],
            modelIdentity: CohereTranscriber.modelIdentity,
            makeVAD: makeVAD,
            decode: decoder,
            rawCache: partialCache
        )
        #expect(resumed.cacheHits == 1)
        #expect(resumed.decoderCalls == 1)
        #expect(resumed.words == cold.words)
        #expect(resumed.language == cold.language)

        // 5. Stale / corrupt cache (wrong model identity & invalid inverted timestamps) -> ignored cleanly, identical final
        let staleCache = CohereRawCache(entries: [
            CohereRawCacheKey(modelIdentity: "stale-model@0000", pcmSha256: String(repeating: "a", count: 64), sampleCount: 100):
                CohereRecognizedWords(text: "stale", words: [CohereRawWord(text: "stale", startMs: 0, endMs: 100)]),
            CohereRawCacheKey(modelIdentity: CohereTranscriber.modelIdentity, pcmSha256: String(repeating: "b", count: 64), sampleCount: 100):
                CohereRecognizedWords(text: "corrupt", words: [CohereRawWord(text: "corrupt", startMs: 500, endMs: 100)]),
        ])
        let fromStale = try CohereFinalPipeline.run(
            tracks: [track],
            modelIdentity: CohereTranscriber.modelIdentity,
            makeVAD: makeVAD,
            decode: decoder,
            rawCache: staleCache
        )
        #expect(fromStale.words == cold.words)
        #expect(fromStale.language == cold.language)
    }

    @Test func cohereTranscriberStreamsLongAudioInBoundedSpansAndChecksMemoryUpfront() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-bounded-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let verifier = try installFakeCohereModel(in: dir)
        let wav = dir.appendingPathComponent("long.wav")
        // 35 seconds of audio (> 24s context cap) so streaming must split into bounded spans.
        try writeWav(to: wav, seconds: 35, amplitude: 0.25)

        // 1. Low memory must fail BEFORE any VAD frame or decoder call runs.
        let vadFramesOnLowMem = Mutex(0)
        let lowMemTranscriber = CohereTranscriber(
            models: .init(root: dir, verifier: verifier),
            runtime: CohereSpeechRuntime(
                makeDecoder: { config in FakeCohereDecoder(config: config, result: CohereRecognizedWords(text: "", words: [])) },
                makeDetector: { _ in FakeDetector() }
            ),
            vadFactory: { _ in
                return { _ in
                    vadFramesOnLowMem.withLock { $0 += 1 }
                    return 0.95
                }
            },
            availableMemory: { 200 << 20 },
            physicalCores: { 4 }
        )
        let lowReq = TranscriptionRequest(url: wav, language: "", resume: nil, allowDownload: false, speakers: nil)
        await #expect(throws: JobFailure.memory) {
            _ = try await lowMemTranscriber.transcribe(lowReq) { _ in }
        }
        #expect(vadFramesOnLowMem.withLock { $0 } == 0)

        // 2. Normal memory: every decoded slice must be strictly bounded by SpeechGate's 15 s limit (<= 240,000 + pre-roll samples), never the full 35s.
        let maxDecodedSlice = Mutex(0)
        let sliceCount = Mutex(0)
        let runtime = CohereSpeechRuntime(
            makeDecoder: { config in
                FakeCohereDecoder(config: config) { slice in
                    maxDecodedSlice.withLock { $0 = max($0, slice.count) }
                    sliceCount.withLock { $0 += 1 }
                    return CohereRecognizedWords(
                        text: "Buongiorno a tutti oggi parliamo.",
                        words: [
                            CohereRawWord(text: "Buongiorno", startMs: 100, endMs: 400),
                            CohereRawWord(text: "a", startMs: 420, endMs: 500),
                            CohereRawWord(text: "tutti", startMs: 520, endMs: 800),
                            CohereRawWord(text: "oggi", startMs: 820, endMs: 1050),
                            CohereRawWord(text: "parliamo.", startMs: 1080, endMs: 1400),
                        ]
                    )
                }
            },
            makeDetector: { _ in FakeDetector() }
        )
        let transcriber = CohereTranscriber(
            models: .init(root: dir, verifier: verifier),
            runtime: runtime,
            availableMemory: { 2 << 30 },
            physicalCores: { 4 }
        )
        let result = try await transcriber.transcribe(lowReq) { _ in }
        #expect(sliceCount.withLock { $0 } >= 2)
        #expect(maxDecodedSlice.withLock { $0 } <= 16 * CohereFinal.rate)
        #expect(result.reportedLanguage == "it")
    }

    @Test func cohereTranscriberPersistsRawCacheAcrossTranscriptionJobPauseResumeAndAdapterRecreation() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-resume-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let modelsDir = dir.appendingPathComponent("models", isDirectory: true)
        let verifier = try installFakeCohereModel(in: modelsDir)

        // Create a real NoteStore with a 35s audio note so SpeechGate splits into >= 2 spans.
        let notesRoot = dir.appendingPathComponent("notes", isDirectory: true)
        let store = try NoteStore(root: notesRoot)
        let note = Note(title: "Cohere Resume", audioFilename: "audio.wav")
        try await store.create(note)
        let audioURL = store.audioURL(for: note)
        try writeWav(to: audioURL, seconds: 35, amplitude: 0.25)

        let totalDecoderCalls = Mutex(0)
        let stopSignal = StopSignal()

        func makeTranscriber(pauseAfterFirstDecode: Bool) -> CohereTranscriber {
            let runtime = CohereSpeechRuntime(
                makeDecoder: { config in
                    FakeCohereDecoder(config: config) { _ in
                        if pauseAfterFirstDecode && totalDecoderCalls.withLock({ $0 }) == 1 {
                            throw CancellationError()
                        }
                        let count = totalDecoderCalls.withLock { $0 += 1; return $0 }
                        if pauseAfterFirstDecode && count == 1 {
                            stopSignal.stop(.pause(.user))
                        }
                        return CohereRecognizedWords(
                            text: "Buongiorno a tutti oggi parliamo.",
                            words: [
                                CohereRawWord(text: "Buongiorno", startMs: 100, endMs: 400),
                                CohereRawWord(text: "a", startMs: 420, endMs: 500),
                                CohereRawWord(text: "tutti", startMs: 520, endMs: 800),
                                CohereRawWord(text: "oggi", startMs: 820, endMs: 1050),
                                CohereRawWord(text: "parliamo.", startMs: 1080, endMs: 1400),
                            ]
                        )
                    }
                },
                makeDetector: { _ in FakeDetector() }
            )
            // Uses default shipping CohereDiskRawCache inside the note's work/ directory.
            return CohereTranscriber(
                models: .init(root: modelsDir, verifier: verifier),
                runtime: runtime,
                availableMemory: { 2 << 30 },
                physicalCores: { 4 }
            )
        }

        struct SimpleHost: TranscriptionJobHost {
            func jobSettings() async -> JobSettings {
                JobSettings(allowSpeechDownload: false, identifySpeakers: false, allowSpeakerDownload: false)
            }
            func applySpeakers(_ analysis: SpeakerAnalysis, to noteID: UUID, generation: Int) async throws {}
        }
        struct NoSpeakers: SpeakerAnalyzing {
            var modelInstallBytes: Int64 { 0 }
            func modelStatus() async -> ModelPartStatus { .notDownloaded }
            func refreshModelStatus() async -> ModelPartStatus { .notDownloaded }
            func installModels(progress: @escaping @Sendable (InstallProgress) -> Void) async throws {}
            func analyze(url: URL, words: [Word], allowDownload: Bool,
                         progress: @escaping @Sendable (SpeakerAnalysisEvent) -> Void) async throws -> SpeakerAnalysis {
                SpeakerAnalysis(turns: [], prints: [], streaming: false)
            }
        }

        let checkpoints = CheckpointFiles(notes: store)
        let provenance = ProvenanceFiles(notes: store)
        let clock = FakeClock(now: Date(timeIntervalSince1970: 1_700_000_000))
        let jobRecord = Job(noteID: note.id, seq: 1, kind: .transcribe, enqueuedAt: clock.now,
                            recognizer: SpeechRecognizer.cohereNano.rawValue)

        // Run 1: pauses right after decoding span 1 (raw cache persisted to work/cohere-raw-cache.json).
        let job1 = TranscriptionJob(
            notes: store,
            transcriber: makeTranscriber(pauseAfterFirstDecode: true),
            analyzer: NoSpeakers(),
            checkpoints: checkpoints,
            provenance: provenance,
            host: SimpleHost(),
            clock: clock
        )
        let outcome1 = await job1.run(jobRecord, stop: stopSignal) { _ in }
        #expect(outcome1 == .paused(.user))
        #expect(totalDecoderCalls.withLock { $0 } == 1)
        let cacheFile = audioURL.deletingLastPathComponent()
            .appendingPathComponent("work", isDirectory: true)
            .appendingPathComponent("cohere-raw-cache.jsonl")
        #expect(FileManager.default.fileExists(atPath: cacheFile.path))

        // Run 2: brand-new CohereTranscriber & TranscriptionJob (simulating app restart / adapter recreation).
        let job2 = TranscriptionJob(
            notes: store,
            transcriber: makeTranscriber(pauseAfterFirstDecode: false),
            analyzer: NoSpeakers(),
            checkpoints: checkpoints,
            provenance: provenance,
            host: SimpleHost(),
            clock: clock
        )
        let outcome2 = await job2.run(jobRecord, stop: StopSignal()) { _ in }
        #expect(outcome2 == .done)
        // Span 1 was reused from disk raw cache; only the remaining span(s) decoded on Run 2.
        #expect(totalDecoderCalls.withLock { $0 } == 3) // 35s / 15s durationLimit = 3 spans total, 0 re-decodes!

        let saved = try #require(await store.note(note.id))
        #expect(saved.language == "it")
        #expect(saved.recordingDetails?.writingDown?.recognitionProfile == CohereFinalProfile.vadFinalV1.rawValue)
        // work/ directory (including cohere-raw-cache.json) is cleaned up on job completion.
        #expect(!FileManager.default.fileExists(atPath: cacheFile.path))
    }

    @Test func recordingRejectsPartialResultsAndMismatchedModelAndSampleCount() throws {
        let pcm = [Float](repeating: 0.25, count: 32_000) + [Float](repeating: 0, count: 16_000)
        let cache = CohereRawCache()
        let calls = Mutex(0)
        func run(_ model: String, partial: Bool) throws -> [DraftWord] {
            let session = try CohereRecordingSession(
                rate: 16_000,
                probability: { $0.contains(0.25) ? 1 : 0 }, cache: cache, modelIdentity: model,
                makeDecoder: {
                    FakeCohereDecoder(config: CohereConfig(CohereFiles(root: FileManager.default.temporaryDirectory),
                                                          physicalCores: 4, language: nil, preferMetal: false)) { _ in
                        calls.withLock { $0 += 1 }
                        return CohereRecognizedWords(text: model, words: [.init(text: model, startMs: 100, endMs: 500)],
                                                     partial: partial)
                    }
                }
            )
            var words: [DraftWord] = []
            for start in stride(from: 0, to: pcm.count, by: 16_000) {
                words += try session.consume(Array(pcm[start..<(start + 16_000)]), check: { _ in })
            }
            return words
        }
        #expect(try run("one", partial: true).isEmpty)
        #expect(try run("one", partial: false).map(\.text) == ["one"])
        #expect(try run("one", partial: false).map(\.text) == ["one"])
        #expect(try run("two", partial: false).map(\.text) == ["two"])
        #expect(calls.withLock { $0 } == 3)
        var key = CohereRawCacheKey(modelIdentity: "two", pcm: pcm)
        cache.set(CohereRecognizedWords(text: "", words: []), for: key)
        #expect(cache.get(key) != nil)
        key.sampleCount -= 1
        #expect(cache.get(key) == nil)
    }

    @Test func modelIdentityInvalidatesUnpatchedRawCacheEntries() throws {
        let legacyIdentity = "\(ModelCatalog.cohereNanoProvenanceModel);transcribe.cpp@fcdf11ce"
        #expect(CohereTranscriber.modelIdentity != legacyIdentity)
        #expect(CohereTranscriber.modelIdentity.contains("align=auto-cjk-1"))

        let pcm = [Float](repeating: 0.25, count: CohereFinal.rate)
        let span = CohereFinal.Span(startSample: 0, endSample: pcm.count, reason: "speech")
        let sha = CohereFinal.pcmSHA256(pcm)
        let staleCache = CohereRawCache(entries: [
            CohereRawCacheKey(modelIdentity: legacyIdentity, pcmSha256: sha, sampleCount: pcm.count):
                CohereRecognizedWords(text: "越南一碗面", words: [CohereRawWord(text: "越南一碗面", startMs: 0, endMs: 1000)]),
        ])
        let track = CohereFinalPipeline.TrackInput(id: "t", speaker: "ada", pcm16k: pcm)
        let output = try CohereFinalPipeline.run(
            tracks: [CohereFinalPipeline.TrackInput(
                id: track.id, speaker: track.speaker, pcmCount: pcm.count,
                readSlice: { Array(pcm[$0]) }, precomputedSpans: [span]
            )],
            modelIdentity: CohereTranscriber.modelIdentity,
            makeVAD: { { _ in 1.0 } },
            decode: { _ in
                CohereRecognizedWords(
                    text: "越南",
                    words: [
                        CohereRawWord(text: "越", startMs: 100, endMs: 250),
                        CohereRawWord(text: "南", startMs: 250, endMs: 420),
                    ]
                )
            },
            rawCache: staleCache
        )
        #expect(output.cacheHits == 0)
        #expect(output.decoderCalls == 1)
        #expect(output.words.map(\.text) == ["越", "南"])
    }

    @Test func missingCohereRequiresExplicitConsentBeforeAnyDownload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-consent-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let installCalls = Mutex(0)
        let transcriber = CohereTranscriber(
            models: .init(
                root: root,
                online: { true },
                install: { _, _ in
                    installCalls.withLock { $0 += 1 }
                    return .installed()
                }
            ),
            runtime: CohereSpeechRuntime(
                makeDecoder: { config in FakeCohereDecoder(config: config, result: CohereRecognizedWords(text: "", words: [])) },
                makeDetector: { _ in FakeDetector() }
            ),
            availableMemory: { CohereMemory.beforeLoadBytes },
            physicalCores: { 4 }
        )
        #expect(await transcriber.assetStatus(locale: Locale(identifier: "en-US")) == .notDownloaded)
        await #expect(throws: TranscriptionError.needsConsent) {
            _ = try await transcriber.transcribe(
                TranscriptionRequest(url: root.appendingPathComponent("audio.wav"), language: "en-US", allowDownload: false)
            ) { _ in }
        }
        #expect(installCalls.withLock { $0 } == 0, "No transfer may occur before explicit user consent")
    }

    @Test func fullDiskCacheHitSkipsMakeDecoderEntirely() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-lazy-load-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let modelsDir = dir.appendingPathComponent("models", isDirectory: true)
        try FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
        let verifier = try installFakeCohereModel(in: modelsDir)

        // Write a 4 s voiced WAV inside a note directory with a `work/` sibling for CohereDiskRawCache.
        let noteDir = dir.appendingPathComponent("note", isDirectory: true)
        try FileManager.default.createDirectory(at: noteDir, withIntermediateDirectories: true)
        let audioURL = noteDir.appendingPathComponent("audio.wav")
        try writeWav(to: audioURL, seconds: 4)

        let makeDecoderCalls = Mutex(0)
        func makeTranscriber() -> CohereTranscriber {
            let runtime = CohereSpeechRuntime(
                makeDecoder: { config in
                    makeDecoderCalls.withLock { $0 += 1 }
                    return FakeCohereDecoder(config: config, backend: "metal") { _ in
                        CohereRecognizedWords(
                            text: "Hello world.",
                            words: [
                                CohereRawWord(text: "Hello", startMs: 100, endMs: 400),
                                CohereRawWord(text: "world.", startMs: 450, endMs: 900),
                            ]
                        )
                    }
                },
                makeDetector: { _ in FakeDetector() }
            )
            return CohereTranscriber(
                models: .init(root: modelsDir, verifier: verifier),
                runtime: runtime,
                vadFactory: { _ in { _ in 1.0 } },
                availableMemory: { 2 << 30 },
                physicalCores: { 4 },
                preferMetal: true
            )
        }

        // Cold run populates `work/cohere-raw-cache.jsonl` and loads the decoder once.
        let cold = try await makeTranscriber().transcribe(
            TranscriptionRequest(url: audioURL, language: "en-US", allowDownload: false)
        ) { _ in }
        #expect(makeDecoderCalls.withLock { $0 } == 1)
        #expect(cold.segments.flatMap(\.words).map(\.text) == ["Hello", "world."])

        // Warm run: 100% cache hit in CohereDiskRawCache must NOT call makeDecoder at all.
        let warm = try await makeTranscriber().transcribe(
            TranscriptionRequest(url: audioURL, language: "en-US", allowDownload: false)
        ) { _ in }
        #expect(makeDecoderCalls.withLock { $0 } == 1, "100% cache hit must skip GGUF load / makeDecoder")
        #expect(warm.segments.flatMap(\.words).map(\.text) == cold.segments.flatMap(\.words).map(\.text))
        #expect(warm.reportedLanguage == cold.reportedLanguage)
        #expect(warm.recognitionProfile == cold.recognitionProfile)
    }

    @Test func fullCpuCacheDoesNotBypassMetalWhenMetalBecomesAvailable() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-backend-full-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let modelsDir = dir.appendingPathComponent("models", isDirectory: true)
        try FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
        let verifier = try installFakeCohereModel(in: modelsDir)

        let noteDir = dir.appendingPathComponent("note", isDirectory: true)
        try FileManager.default.createDirectory(at: noteDir, withIntermediateDirectories: true)
        let audioURL = noteDir.appendingPathComponent("audio.wav")
        try writeWav(to: audioURL, seconds: 4)

        func makeTranscriber(backend: String, text: String,
                             onLoad: @escaping @Sendable () -> Void,
                             onDecode: @escaping @Sendable () -> Void) -> CohereTranscriber {
            let runtime = CohereSpeechRuntime(
                makeDecoder: { config in
                    onLoad()
                    return FakeCohereDecoder(config: config, backend: backend) { _ in
                        onDecode()
                        return CohereRecognizedWords(
                            text: text,
                            words: [CohereRawWord(text: text, startMs: 100, endMs: 500)]
                        )
                    }
                },
                makeDetector: { _ in FakeDetector() }
            )
            return CohereTranscriber(
                models: .init(root: modelsDir, verifier: verifier),
                runtime: runtime,
                vadFactory: { _ in { _ in 1.0 } },
                availableMemory: { 2 << 30 },
                physicalCores: { 4 },
                preferMetal: true
            )
        }

        // Run 1: earlier Metal fallback writes `backend=cpu` into CohereDiskRawCache.
        let run1Loads = Mutex(0), run1Decodes = Mutex(0), run1Events = Mutex<[TranscriptionEvent]>([])
        let cpuResult = try await makeTranscriber(
            backend: "cpu", text: "CPU",
            onLoad: { run1Loads.withLock { $0 += 1 } },
            onDecode: { run1Decodes.withLock { $0 += 1 } }
        ).transcribe(TranscriptionRequest(url: audioURL, language: "en-US", allowDownload: false)) { event in
            run1Events.withLock { $0.append(event) }
        }
        #expect(run1Loads.withLock { $0 } == 1)
        #expect(run1Decodes.withLock { $0 } == 1)
        #expect(run1Events.withLock { $0.contains(.decodingOnProcessor) }, "the speakers have to wait")
        #expect(cpuResult.segments.flatMap(\.words).map(\.text) == ["CPU"])

        // Run 2: Metal is still unavailable (fallback returns `cpu`); loader verifies backend, then reuses CPU cache.
        let run2Loads = Mutex(0), run2Decodes = Mutex(0)
        let stillCpu = try await makeTranscriber(
            backend: "cpu", text: "CPU-unused",
            onLoad: { run2Loads.withLock { $0 += 1 } },
            onDecode: { run2Decodes.withLock { $0 += 1 } }
        ).transcribe(TranscriptionRequest(url: audioURL, language: "en-US", allowDownload: false)) { _ in }
        #expect(run2Loads.withLock { $0 } == 1, "must verify backend eligibility before reusing CPU fallback cache")
        #expect(run2Decodes.withLock { $0 } == 0, "once CPU fallback is confirmed, CPU cache still avoids decode")
        #expect(stillCpu.segments.flatMap(\.words).map(\.text) == ["CPU"])

        // Run 3: Metal becomes available again (`metal`); must NOT return stale CPU words.
        let run3Loads = Mutex(0), run3Decodes = Mutex(0), run3Events = Mutex<[TranscriptionEvent]>([])
        let metalResult = try await makeTranscriber(
            backend: "metal", text: "Metal",
            onLoad: { run3Loads.withLock { $0 += 1 } },
            onDecode: { run3Decodes.withLock { $0 += 1 } }
        ).transcribe(TranscriptionRequest(url: audioURL, language: "en-US", allowDownload: false)) { event in
            run3Events.withLock { $0.append(event) }
        }
        #expect(run3Loads.withLock { $0 } == 1)
        #expect(run3Decodes.withLock { $0 } == 1)
        #expect(run3Events.withLock { !$0.contains(.decodingOnProcessor) })
        #expect(metalResult.segments.flatMap(\.words).map(\.text) == ["Metal"])
    }

    @Test func partialMetalCacheHitReRunsConsistentlyWhenLazyLoadFallsBackToCpu() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-backend-partial-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let modelsDir = dir.appendingPathComponent("models", isDirectory: true)
        try FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
        let verifier = try installFakeCohereModel(in: modelsDir)

        let noteDir = dir.appendingPathComponent("note", isDirectory: true)
        try FileManager.default.createDirectory(at: noteDir, withIntermediateDirectories: true)
        let audioURL = noteDir.appendingPathComponent("audio.wav")
        // 20 s voiced WAV -> 2 spans under 15 s WhistleSpeechGate durationLimit.
        try writeWav(to: audioURL, seconds: 20)

        // Seed only span 1 in CohereDiskRawCache under `backend=metal` by cancelling after span 1.
        let span1Done = Mutex(0)
        let seedRuntime = CohereSpeechRuntime(
            makeDecoder: { config in
                FakeCohereDecoder(config: config, backend: "metal") { _ in
                    let n = span1Done.withLock { $0 += 1; return $0 }
                    if n == 2 { throw CancellationError() }
                    return CohereRecognizedWords(
                        text: "Metal1",
                        words: [CohereRawWord(text: "Metal1", startMs: 100, endMs: 400)]
                    )
                }
            },
            makeDetector: { _ in FakeDetector() }
        )
        let seeder = CohereTranscriber(
            models: .init(root: modelsDir, verifier: verifier),
            runtime: seedRuntime,
            vadFactory: { _ in { _ in 1.0 } },
            availableMemory: { 2 << 30 },
            physicalCores: { 4 },
            preferMetal: true
        )
        await #expect(throws: CancellationError.self) {
            _ = try await seeder.transcribe(TranscriptionRequest(url: audioURL, language: "en-US", allowDownload: false)) { _ in }
        }

        // Run 2: span 1 hits Metal cache, span 2 misses -> lazy load falls back to `cpu`.
        // Pipeline must re-run consistently on `cpu` for BOTH spans (no mixed Metal/CPU words), loading only once.
        let run2Loads = Mutex(0)
        let run2Decodes = Mutex(0)
        let fallbackRuntime = CohereSpeechRuntime(
            makeDecoder: { config in
                run2Loads.withLock { $0 += 1 }
                return FakeCohereDecoder(config: config, backend: "cpu") { _ in
                    let idx = run2Decodes.withLock { $0 += 1; return $0 }
                    return CohereRecognizedWords(
                        text: "Cpu\(idx)",
                        words: [CohereRawWord(text: "Cpu\(idx)", startMs: 100, endMs: 400)]
                    )
                }
            },
            makeDetector: { _ in FakeDetector() }
        )
        let transcriber = CohereTranscriber(
            models: .init(root: modelsDir, verifier: verifier),
            runtime: fallbackRuntime,
            vadFactory: { _ in { _ in 1.0 } },
            availableMemory: { 2 << 30 },
            physicalCores: { 4 },
            preferMetal: true
        )
        let draft = Mutex<[Int: [String]]>([:])
        let result = try await transcriber.transcribe(
            TranscriptionRequest(url: audioURL, language: "en-US", allowDownload: false)
        ) { event in
            guard case .passages(let passages) = event else { return }
            for passage in passages {
                let shown = draft.withLock { $0.updateValue(passage.words.map(\.text), forKey: passage.number) }
                #expect(shown == nil, "the Metal words were never shown")
            }
        }
        #expect(draft.withLock { $0 } == [0: ["Cpu1"], 1: ["Cpu2"]])
        #expect(run2Loads.withLock { $0 } == 1, "decoder is loaded once on span 2 miss and reused for consistent re-run")
        #expect(run2Decodes.withLock { $0 } == 2)
        #expect(result.segments.flatMap(\.words).map(\.text) == ["Cpu1", "Cpu2"])
    }
}
