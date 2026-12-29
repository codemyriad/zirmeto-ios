import AVFoundation
import ZirmetoCore
import ZirmetoEngine
import ZirmetoNotebook
import ZirmetoWhistle
import Foundation
import Synchronization

/// Pure orchestration of the canonical Cohere final transcription contract (`contract/TRANSCRIPTION-PARITY.md` §3.3, D120).
/// Operates on canonical 16 kHz mono float32 PCM tracks with per-track Silero/SpeechGate segmentation
/// (`cohere-vad-final-v1`), exact placement/ordering rules, raw PCM-keyed caching, and offline `lid.176.ftz`
/// final-text language labeling.
public enum CohereFinalPipeline {
    public struct TrackInput: Sendable {
        public var id: String
        public var speaker: String
        public var pcmCount: Int
        public var readSlice: @Sendable (Range<Int>) throws -> [Float]
        /// Optional pre-scanned `WhistleSpeechGate` spans produced while streaming PCM to disk in bounded blocks.
        public var precomputedSpans: [CohereFinal.Span]?
        /// Optional pre-verified PCM SHA-256 keys parallel to `precomputedSpans`. When present for a span,
        /// `CohereFinalPipeline` checks `rawCache` using the precomputed key without calling `readSlice`,
        /// allowing Stop-time resume to seek past verified closed spans without re-spooling their PCM.
        public var precomputedSpanPCMHashes: [String?]?
        public var offsetMs: Double
        public var sessionPresence: [Range<Int64>]?
        public var audioEndMs: Int64?

        public init(id: String = "track",
                    speaker: String = "",
                    pcm16k: [Float],
                    offsetMs: Double = 0,
                    sessionPresence: [Range<Int64>]? = nil,
                    audioEndMs: Int64? = nil) {
            self.id = id
            self.speaker = speaker
            self.pcmCount = pcm16k.count
            self.readSlice = { range in Array(pcm16k[range]) }
            self.precomputedSpans = nil
            self.precomputedSpanPCMHashes = nil
            self.offsetMs = offsetMs
            self.sessionPresence = sessionPresence
            self.audioEndMs = audioEndMs
        }

        public init(id: String = "track",
                    speaker: String = "",
                    pcmCount: Int,
                    readSlice: @escaping @Sendable (Range<Int>) throws -> [Float],
                    precomputedSpans: [CohereFinal.Span]? = nil,
                    precomputedSpanPCMHashes: [String?]? = nil,
                    offsetMs: Double = 0,
                    sessionPresence: [Range<Int64>]? = nil,
                    audioEndMs: Int64? = nil) {
            self.id = id
            self.speaker = speaker
            self.pcmCount = pcmCount
            self.readSlice = readSlice
            self.precomputedSpans = precomputedSpans
            self.precomputedSpanPCMHashes = precomputedSpanPCMHashes
            self.offsetMs = offsetMs
            self.sessionPresence = sessionPresence
            self.audioEndMs = audioEndMs
        }
    }

    public struct PlannedSegment: Equatable, Sendable {
        public var trackOrder: Int
        public var startSample: Int
        public var endSample: Int
        public var reason: String

        public init(trackOrder: Int, startSample: Int, endSample: Int, reason: String) {
            self.trackOrder = trackOrder
            self.startSample = startSample
            self.endSample = endSample
            self.reason = reason
        }
    }

    public struct Output: Equatable, Sendable {
        public var words: [Word]
        public var language: String
        public var profile: CohereFinalProfile
        public var emittedSegments: [PlannedSegment]
        public var cacheHits: Int
        /// Calls to the primary decoder. A partial passage may also invoke the recovery hook.
        public var decoderCalls: Int

        public init(words: [Word],
                    language: String,
                    profile: CohereFinalProfile = .default,
                    emittedSegments: [PlannedSegment],
                    cacheHits: Int = 0,
                    decoderCalls: Int = 0) {
            self.words = words
            self.language = language
            self.profile = profile
            self.emittedSegments = emittedSegments
            self.cacheHits = cacheHits
            self.decoderCalls = decoderCalls
        }
    }

    /// Runs the full deterministic Cohere final pipeline (`cohere-vad-final-v1`) over one or more 16 kHz mono float32 tracks.
    /// Cold output is authoritative; a `rawCache` hit replaces only the `decode` call and never alters placement,
    /// presence filtering, or language labeling.
    /// A partial decode may be retried on the same samples. Neither result enters the raw cache.
    /// `onPassage` gets each span's number, its words as `Output` has them, and whether they came from the cache.
    public static func run(
        tracks: [TrackInput],
        modelIdentity: String,
        makeVAD: () throws -> ([Float]) throws -> Float,
        decode: ([Float]) throws -> CohereRecognizedWords,
        recoverPartial: (([Float], CohereRecognizedWords) throws -> CohereRecognizedWords)? = nil,
        rawCache: (any CohereRawCaching)? = nil,
        languageClassifier: @escaping @Sendable () -> CohereLanguage.Classifier? = CohereLanguage.defaultClassifier,
        checkCancellation: () throws -> Void = {},
        onPassage: (_ number: Int, _ words: [Word], _ cached: Bool) -> Void = { _, _, _ in },
        onProgress: (Int, Int) -> Void = { _, _ in }
    ) throws -> Output {
        var evidence = CohereLanguage.Evidence(classifier: languageClassifier)
        var allEmitted: [(trackOrder: Int, word: Word)] = []
        var emittedSegments: [PlannedSegment] = []
        var cacheHits = 0
        var decoderCalls = 0

        struct TrackPlan {
            let order: Int
            let track: TrackInput
            let spans: [CohereFinal.Span]
        }

        // Step 1: Per-track SpeechGate spans (resetting VAD/HPF state on every track boundary), kept unchanged (D120).
        var plans: [TrackPlan] = []
        plans.reserveCapacity(tracks.count)
        var totalSamplesToProcess = 0
        for (order, track) in tracks.enumerated() {
            try checkCancellation()
            let spans: [CohereFinal.Span]
            if let precomputed = track.precomputedSpans {
                spans = precomputed
            } else if track.pcmCount == 0 {
                spans = []
            } else {
                let probability = try makeVAD()
                var gate = WhistleSpeechGate()
                var rawSegments: [WhistleSegment] = []
                let blockSize = CohereFinal.rate // 1 second bounded block
                var cursor = 0
                while cursor < track.pcmCount {
                    try checkCancellation()
                    let end = min(track.pcmCount, cursor + blockSize)
                    let block = try track.readSlice(cursor..<end)
                    rawSegments.append(contentsOf: try gate.feed(block, probability: probability))
                    cursor = end
                }
                rawSegments.append(contentsOf: gate.flush())
                spans = rawSegments.map {
                    CohereFinal.Span(startSample: $0.startSample, endSample: $0.endSample, reason: $0.reason)
                }
            }

            for span in spans {
                totalSamplesToProcess += max(0, span.endSample - span.startSample)
            }
            plans.append(TrackPlan(order: order, track: track, spans: spans))
        }

        func recognizeSpan(_ track: TrackInput, _ span: CohereFinal.Span, precomputedPCMHash: String?) throws -> [Word] {
            let lower = max(0, min(span.startSample, track.pcmCount))
            let upper = max(lower, min(span.endSample, track.pcmCount))
            let sampleCount = upper - lower
            guard sampleCount > 0 else { return [] }
            let raw: CohereRecognizedWords
            if let precomputedPCMHash,
               let cached = rawCache?.get(CohereRawCacheKey(modelIdentity: modelIdentity, pcmSha256: precomputedPCMHash, sampleCount: sampleCount)),
               CohereRawCache.isValid(cached, key: CohereRawCacheKey(modelIdentity: modelIdentity, pcmSha256: precomputedPCMHash, sampleCount: sampleCount)) {
                raw = cached
                cacheHits += 1
            } else {
                let pcm = try track.readSlice(lower..<upper)
                let key = CohereRawCacheKey(modelIdentity: modelIdentity, pcm: pcm)
                if let cached = rawCache?.get(key), CohereRawCache.isValid(cached, key: key) {
                    raw = cached
                    cacheHits += 1
                } else {
                    let primary = try decode(pcm)
                    decoderCalls += 1
                    if primary.partial {
                        // A retry can use a different backend. Neither result belongs in this cache.
                        raw = try recoverPartial?(pcm, primary) ?? primary
                    } else {
                        raw = primary
                        rawCache?.set(raw, for: key)
                    }
                }
            }
            let placed = CohereFinal.placeWords(
                raw: raw,
                segment: span,
                sampleCount: sampleCount,
                offsetMs: track.offsetMs,
                audioEndMs: track.audioEndMs,
                speaker: track.speaker
            )
            return CohereFinal.presentWords(placed, sessionPresence: track.sessionPresence)
        }

        // Step 2: Decode each SpeechGate span once (or reuse its validated raw cache entry).
        var processedSamples = 0
        for plan in plans {
            let hashes = plan.track.precomputedSpanPCMHashes
            for (index, span) in plan.spans.enumerated() {
                try checkCancellation()
                let hash = (hashes != nil && index < hashes!.count) ? hashes![index] : nil
                let hitsBefore = cacheHits
                let words = try recognizeSpan(plan.track, span, precomputedPCMHash: hash)
                onPassage(emittedSegments.count, words, cacheHits > hitsBefore)
                for word in words {
                    allEmitted.append((trackOrder: plan.order, word: word))
                }
                evidence.add(track: plan.order, words: words)
                emittedSegments.append(PlannedSegment(
                    trackOrder: plan.order,
                    startSample: span.startSample,
                    endSample: span.endSample,
                    reason: span.reason
                ))
                processedSamples += max(0, span.endSample - span.startSample)
                onProgress(processedSamples, max(processedSamples, totalSamplesToProcess))
            }
        }

        // Step 3: Canonical session-time/track order and offline final-text language label.
        // D47 quote normalization runs in the shared write/attribution path after speaker attribution and merges.
        let ordered = CohereFinal.canonicalOrder(allEmitted)
        let language = evidence.finish()

        return Output(
            words: ordered,
            language: language,
            profile: .default,
            emittedSegments: emittedSegments,
            cacheHits: cacheHits,
            decoderCalls: decoderCalls
        )
    }
}

/// Cohere Transcribe 2 Nano Q4_K_M over `transcribe.cpp` 0.6.0 (`CohereSpeechRuntime`), implementing the canonical
/// `cohere-vad-final-v1` profile (`contract/TRANSCRIPTION-PARITY.md` §3.3, D120).
///
/// Verifies the pinned GGUF weight SHA-256 (`ModelVerifier`) and pinned Silero VAD v6.3 SHA-256 (`WhistleVAD`),
/// streams canonical 16 kHz mono float32 PCM (`WhistleAudioReader` + `WhistleResampler`) in bounded 1-second blocks
/// through `WhistleSpeechGate` into a temporary PCM spool file, decodes each planned span once with null language /
/// `VERBATIM` / word timestamps while persisting validated raw span results into the note's `work/` cache for
/// pause/resume survival, and labels emitted text offline with hash-pinned `lid.176.ftz`.
///
/// When the GPU decodes, a scan from 0:00 runs on a thread of its own (`ScanThread`) and each span is decoded into that
/// cache as soon as the scan closes it. The pipeline over all spans then finds those results there.
///
/// Both report each span's words for the draft (`TranscriptionEvent.passages`). Words from the cache wait for the first
/// decoded span that can be shown, or for the end of a scan that loaded the model, so a resumed run, or one after live
/// words, goes on from all of them at once.
public struct CohereTranscriber: Transcribing {
    public struct Models: Sendable {
        public typealias Install = @Sendable (Set<ModelPart>, @escaping @Sendable (DownloadProgress) -> Void) async throws
            -> InstallOutcome
        public var root: URL
        public var online: @Sendable () -> Bool
        public var install: Install?
        public var verifier: ModelVerifier
        public var bundle: Bundle

        public init(root: URL, online: @escaping @Sendable () -> Bool = { false }, install: Install? = nil,
                    verifier: ModelVerifier = .shared, bundle: Bundle = .main) {
            self.root = root
            self.online = online
            self.install = install
            self.verifier = verifier
            self.bundle = bundle
        }

        public init(installer: PinnedModelInstaller, root: URL, online: @escaping @Sendable () -> Bool,
                    verifier: ModelVerifier = .shared, bundle: Bundle = .main) {
            self.init(root: root, online: online,
                      install: { try await installer.install($0, speech: ModelCatalog.cohereNano, onProgress: $1) },
                      verifier: verifier, bundle: bundle)
        }

        var speechReady: Bool { ModelCatalog.cohereNano.ready(in: root) }
        var downloadedVADReady: Bool { ModelCatalog.vad.ready(in: root) }
        var downloadedVAD: URL { URL(fileURLWithPath: ModelCatalog.vad.path(in: root, ModelCatalog.sileroVad.name)) }
        var bundledVAD: URL? {
            guard let url = bundle.resourceURL?
                .appendingPathComponent("Whistle", isDirectory: true)
                .appendingPathComponent("silero-vad-6.3.onnx"),
                  FileManager.default.fileExists(atPath: url.path) else {
                return nil
            }
            return url
        }

        var detectorReady: Bool { downloadedVADReady || bundledVAD != nil }

        var needsCheck: Bool {
            !verifier.isChecked(ModelCatalog.cohereNano, in: root)
                || (downloadedVADReady && !verifier.isChecked(ModelCatalog.vad, in: root))
        }

        func checked(cancel: CancelFlag) throws -> URL? {
            let cancelled = { cancel.isSet }
            do {
                guard try verifier.verify(ModelCatalog.cohereNano, in: root, cancelled: cancelled) else {
                    throw TranscriptionError.failed(.modelVerify)
                }
            } catch let error as TranscriptionError {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw TranscriptionError.failed(.model)
            }
            if downloadedVADReady {
                do {
                    if try verifier.verify(ModelCatalog.vad, in: root, cancelled: cancelled) {
                        return downloadedVAD
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Fall back to bundled pinned Silero VAD if available.
                }
            }
            return bundledVAD
        }
    }

    public typealias VADProbabilityFactory = @Sendable (URL) throws -> ([Float]) throws -> Float
    public typealias RawCacheFactory = @Sendable (URL) -> any CohereRawCaching
    typealias VADHandleFactory = @Sendable (URL) throws -> CohereVADHandle

    /// Default pinned Silero VAD v6.3 factory (`WhistleVAD`, verifies SHA-256 `f6f4407b...` + 100 Hz HPF).
    public static let defaultVADFactory: VADProbabilityFactory = { modelURL in
        let detector = try WhistleVAD(model: modelURL)
        return { frame in try detector.probability(frame) }
    }

    static let defaultVADHandleFactory: VADHandleFactory = { modelURL in
        try CohereVADHandle.live(modelURL: modelURL)
    }

    /// Default persistent raw cache inside the note's `work/` directory (cleaned up automatically when
    /// `TranscriptionJob` finishes or discards `work/`).
    public static func defaultRawCache(forAudioURL audioURL: URL) -> any CohereRawCaching {
        let workDir = audioURL.deletingLastPathComponent().appendingPathComponent(CheckpointFiles.directoryName, isDirectory: true)
        return CohereDiskRawCache(fileURL: workDir.appendingPathComponent(CohereDiskRawCache.filename))
    }

    /// Model + runtime identity pinned by weight SHA-256 and alignment patch revision (never just display name)
    /// for raw cache keys. Changing the alignment patch invalidates cached raw runs from the unpatched runtime.
    public static var modelIdentity: String {
        "\(ModelCatalog.cohereNanoProvenanceModel);transcribe.cpp@fcdf11ce;align=auto-cjk-1"
    }

    /// Metal and CPU can return different words and timings for identical PCM.
    /// Resolve this once per loaded model, after native fallback has happened.
    public static func cacheIdentity(_ base: String = modelIdentity, decoder: any CohereDecoding) -> String {
        "\(base);backend=\(decoder.selectedBackend)"
    }

    /// True when `backend` names a Metal backend (`metal` or `mtl<digits>`).
    static func isMetalBackend(_ backend: String) -> Bool {
        let name = backend.lowercased()
        let numberedMetal = name.hasPrefix("mtl") && name.count > 3
            && name.dropFirst(3).allSatisfy { $0.isASCII && $0.isNumber }
        return name == "metal" || numberedMetal
    }

    /// A Metal decode can hit the token limit and lose all word timings for one span.
    /// Keep the main session for later spans. Open a short-lived CPU session only when
    /// the device reports enough spare memory for a second model and its workspace.
    static func recoverPartial(
        _ original: CohereRecognizedWords, samples: [Float], backend: String,
        config: CohereConfig, makeDecoder: (CohereConfig) throws -> any CohereDecoding,
        availableMemory: () -> Int64?, checkCancellation: () throws -> Void
    ) throws -> CohereRecognizedWords {
        try checkCancellation()
        // Leave a partial with usable timings alone. The extra model is only for
        // a result that would otherwise fail the entire job with a timing error.
        if (try? CohereWords.decodedWords(original)) != nil { return original }

        guard original.partial, isMetalBackend(backend),
              let free = availableMemory(), free >= CohereMemory.beforeLoadBytes else {
            throw JobFailure.timings
        }
        var cpuConfig = config
        cpuConfig.preferMetal = false
        do {
            let cpu = try makeDecoder(cpuConfig)
            try checkCancellation()
            guard cpu.selectedBackend.lowercased() == "cpu",
                  let free = availableMemory(), free >= CohereMemory.beforeWindowBytes else {
                throw JobFailure.timings
            }
            let candidate = try cpu.decode(samples, language: nil)
            try checkCancellation()
            if !candidate.partial, candidate.words.allSatisfy({ $0.endMs <= Int64(Int32.max) }),
               let words = try? CohereWords.decodedWords(candidate), !words.isEmpty {
                return candidate
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // The extra model is optional. Keep the primary failure if recovery fails.
        }
        try checkCancellation()
        throw JobFailure.timings
    }

    private let models: Models
    private let runtime: CohereSpeechRuntime
    private let rawCacheFactory: RawCacheFactory
    private let vadHandleFactory: VADHandleFactory
    private let cursorURLFactory: @Sendable (URL) -> URL
    private let spansURLFactory: @Sendable (URL) -> URL
    private let onAudioRead: (@Sendable (Range<Int64>) -> Void)?
    private let languageClassifier: @Sendable () -> CohereLanguage.Classifier?
    private let availableMemory: @Sendable () -> Int64?
    private let physicalCores: @Sendable () -> Int
    private let preferMetal: Bool
    private let thread: InferenceThread
    private let nanoTime: @Sendable () -> UInt64

    public init(models: Models,
                runtime: CohereSpeechRuntime,
                rawCache: (any CohereRawCaching)? = nil,
                rawCacheFactory: RawCacheFactory? = nil,
                vadFactory: VADProbabilityFactory? = nil,
                languageClassifier: @escaping @Sendable () -> CohereLanguage.Classifier? = CohereLanguage.defaultClassifier,
                availableMemory: @escaping @Sendable () -> Int64? = TranscriptionJob.availableMemory,
                physicalCores: @escaping @Sendable () -> Int = { ProcessInfo.processInfo.processorCount },
                preferMetal: Bool = true,
                nanoTime: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
        let resolvedFactory: RawCacheFactory
        if let rawCache {
            resolvedFactory = { _ in rawCache }
        } else if let rawCacheFactory {
            resolvedFactory = rawCacheFactory
        } else {
            resolvedFactory = CohereTranscriber.defaultRawCache(forAudioURL:)
        }
        let resolvedVAD: VADHandleFactory
        if let vadFactory {
            resolvedVAD = { url in .stateless(probability: try vadFactory(url)) }
        } else {
            resolvedVAD = CohereTranscriber.defaultVADHandleFactory
        }
        self.init(models: models, runtime: runtime, rawCacheFactory: resolvedFactory,
                  vadHandleFactory: resolvedVAD, languageClassifier: languageClassifier,
                  availableMemory: availableMemory, physicalCores: physicalCores, preferMetal: preferMetal,
                  thread: .speech, nanoTime: nanoTime)
    }

    init(models: Models,
         runtime: CohereSpeechRuntime,
         rawCacheFactory: @escaping RawCacheFactory = CohereTranscriber.defaultRawCache(forAudioURL:),
         vadFactory: @escaping VADProbabilityFactory,
         languageClassifier: @escaping @Sendable () -> CohereLanguage.Classifier? = CohereLanguage.defaultClassifier,
         availableMemory: @escaping @Sendable () -> Int64?,
         physicalCores: @escaping @Sendable () -> Int,
         preferMetal: Bool = true,
         thread: InferenceThread,
         nanoTime: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
        self.init(models: models, runtime: runtime, rawCacheFactory: rawCacheFactory,
                  vadHandleFactory: { url in .stateless(probability: try vadFactory(url)) },
                  languageClassifier: languageClassifier, availableMemory: availableMemory,
                  physicalCores: physicalCores, preferMetal: preferMetal, thread: thread, nanoTime: nanoTime)
    }

    init(models: Models,
         runtime: CohereSpeechRuntime,
         rawCacheFactory: @escaping RawCacheFactory = CohereTranscriber.defaultRawCache(forAudioURL:),
         vadHandleFactory: @escaping VADHandleFactory = CohereTranscriber.defaultVADHandleFactory,
         cursorURLFactory: @escaping @Sendable (URL) -> URL = CohereCursorCheckpoint.defaultURL(forAudioURL:),
         spansURLFactory: @escaping @Sendable (URL) -> URL = CohereClosedSpanLog.defaultURL(forAudioURL:),
         onAudioRead: (@Sendable (Range<Int64>) -> Void)? = nil,
         languageClassifier: @escaping @Sendable () -> CohereLanguage.Classifier? = CohereLanguage.defaultClassifier,
         availableMemory: @escaping @Sendable () -> Int64?,
         physicalCores: @escaping @Sendable () -> Int,
         preferMetal: Bool = true,
         thread: InferenceThread = .speech,
         nanoTime: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
        self.models = models
        self.runtime = runtime
        self.rawCacheFactory = rawCacheFactory
        self.vadHandleFactory = vadHandleFactory
        self.cursorURLFactory = cursorURLFactory
        self.spansURLFactory = spansURLFactory
        self.onAudioRead = onAudioRead
        self.languageClassifier = languageClassifier
        self.availableMemory = availableMemory
        self.physicalCores = physicalCores
        self.preferMetal = preferMetal
        self.thread = thread
        self.nanoTime = nanoTime
    }

    public var recognizer: SpeechRecognizer { .cohereNano }

    // Recording never installs or verifies a new weight. A selection that is still being checked can wait for Stop.
    var recordingAssetsReady: Bool {
        models.speechReady && models.detectorReady && models.verifier.isChecked(ModelCatalog.cohereNano, in: models.root)
    }

    func recordingSession(url: URL, rate: Int, cancel: CancelFlag,
                          restored: CohereCursorCheckpoint? = nil) throws -> CohereRecordingSession {
        guard recordingAssetsReady, let vad = try models.checked(cancel: cancel) else { throw JobFailure.model }
        try cancel.check()
        return try CohereRecordingSession(
            rate: rate, vad: try vadHandleFactory(vad), cache: rawCacheFactory(url),
            modelIdentity: Self.modelIdentity,
            makeDecoder: {
                guard recordingAssetsReady else { throw JobFailure.model }
                let files = CohereFiles(root: models.root)
                guard files.present() else { throw JobFailure.model }
                return try runtime.makeDecoder(CohereConfig(files, physicalCores: physicalCores(), language: nil, preferMetal: preferMetal))
            },
            restored: restored
        )
    }

    func rawCache(forAudioURL url: URL) -> any CohereRawCaching {
        rawCacheFactory(url)
    }

    public func segmentation() async -> String? {
        "cohere-final:\(CohereFinalProfile.default.rawValue);fir97-hpf100-silero6.3-gate"
    }

    public func assetStatus(locale: Locale) async -> ModelPartStatus { models.speechReady ? .ready : .notDownloaded }

    public func speechLanguages() async -> [SpeechLanguage] { [] }

    public func runLanguage(requested: String) async -> String? { nil }

    /// Not when the processor decodes the words, nor when the recording was followed so far that under a quarter of
    /// it is left: its words are soon ready, and hearing the speakers apart from them reads the audio once more.
    public func leavesProcessorFree(url: URL, durationMs: Int64) async -> Bool {
        guard preferMetal, runtime.usesGPU() else { return false }
        guard let cursor = CohereCursorCheckpoint.load(from: cursorURLFactory(url)) else { return true }
        let followedMs = Int64(cursor.processedSamples) * 1000 / Int64(CohereFinal.rate)
        return (durationMs - followedMs) * 4 >= durationMs
    }

    public func installAssets(locale: Locale, progress: @escaping @Sendable (InstallProgress) -> Void) async throws {
        guard !models.speechReady, models.install != nil else { return }
        try await install(progress)
    }

    public var assetInstallBytes: Int64 {
        let missing = ModelPlan.of(root: models.root, speech: ModelCatalog.cohereNano).missing.filter { $0.part == .speech }
        return ModelPlan(missing.isEmpty ? [ModelPlan.Item(.speech, [ModelCatalog.cohereNano, ModelCatalog.vad])] : missing).requiredFreeBytes
    }

    public func transcribe(_ request: TranscriptionRequest,
                           events: @escaping @Sendable (TranscriptionEvent) -> Void) async throws -> TranscriptionResult {
        try await prepareModels(allowDownload: request.allowDownload, events: events)
        try Task.checkCancellation()
        let files = CohereFiles(root: models.root)
        guard models.speechReady, files.present() else { throw TranscriptionError.failed(.model) }
        let models = models, runtime = runtime, availableMemory = availableMemory
        let cores = physicalCores(), nanoTime = nanoTime
        let rawCache = rawCacheFactory(request.url)
        let cursorURL = cursorURLFactory(request.url)
        let spansURL = spansURLFactory(request.url)
        let vadHandleFactory = vadHandleFactory, onAudioRead = onAudioRead
        let languageClassifier = languageClassifier
        let preferMetal = preferMetal
        if models.needsCheck { events(.preparingModel(.checking)) }
        let cancel = CancelFlag()
        return try await withTaskCancellationHandler {
            try await thread.run {
                let detectorURL = try models.checked(cancel: cancel)
                let run = Run(
                    files: files,
                    detectorURL: detectorURL,
                    runtime: runtime,
                    rawCache: rawCache,
                    cursorURL: cursorURL,
                    spansURL: spansURL,
                    vadHandleFactory: vadHandleFactory,
                    onAudioRead: onAudioRead,
                    languageClassifier: languageClassifier,
                    availableMemory: availableMemory,
                    physicalCores: cores,
                    preferMetal: preferMetal,
                    nanoTime: nanoTime
                )
                return try run.transcribe(request, cancel: cancel, events: events)
            }
        } onCancel: {
            cancel.set()
        }
    }
}

extension CohereTranscriber {
    private func prepareModels(allowDownload: Bool,
                               events: @escaping @Sendable (TranscriptionEvent) -> Void) async throws {
        let speechReady = models.speechReady
        let parts = ParakeetModels.request(speechReady: speechReady, detectorReady: models.detectorReady,
                                           online: models.online())
        guard !parts.isEmpty else { return }
        if speechReady {
            guard models.install != nil else { return }
            do { try await install { events(.preparingModel($0)) } } catch is CancellationError {
                throw CancellationError()
            } catch {}
            return
        }
        guard allowDownload else { throw TranscriptionError.needsConsent }
        guard models.install != nil else { throw TranscriptionError.failed(.model) }
        events(.preparingModel(.downloading(nil)))
        try await install { events(.preparingModel($0)) }
    }

    private func install(_ report: @escaping @Sendable (InstallProgress) -> Void) async throws {
        guard let install = models.install else { return }
        let outcome = try await install([.speech]) { progress in
            if progress.verifying { return report(.checking) }
            report(.downloading(progress.totalBytes > 0 ? Double(progress.doneBytes) / Double(progress.totalBytes) : nil))
        }
        switch outcome {
        case .installed: return
        case .failed(_, let error, _): throw TranscriptionError.failed(.download(error))
        case .needsConsent: throw TranscriptionError.needsConsent
        }
    }

    struct Run: Sendable {
        let files: CohereFiles
        let detectorURL: URL?
        let runtime: CohereSpeechRuntime
        let rawCache: any CohereRawCaching
        let cursorURL: URL
        let spansURL: URL
        let vadHandleFactory: CohereTranscriber.VADHandleFactory
        let onAudioRead: (@Sendable (Range<Int64>) -> Void)?
        let languageClassifier: @Sendable () -> CohereLanguage.Classifier?
        let availableMemory: @Sendable () -> Int64?
        let physicalCores: Int
        let preferMetal: Bool
        let nanoTime: @Sendable () -> UInt64

        private struct ScanResult {
            let totalSamples: Int
            let duration: TimeInterval
            let spans: [CohereFinal.Span]
            let spanPCMHashes: [String?]?
            let spoolBase: Int
            let verifiedIdentity: String?
        }

        private func eligibleCachedIdentities() -> [String] {
            let prefix = "\(CohereTranscriber.modelIdentity);backend="
            // Only skip loading when a unique cached backend is unambiguously eligible for `preferMetal`:
            // a Metal-preferred run must not accept a stale CPU fallback cache without checking whether
            // Metal is available again, and a CPU-forced run may only reuse CPU entries.
            return rawCache.cachedIdentities(matchingPrefix: prefix).filter { candidate in
                let backend = String(candidate.dropFirst(prefix.count))
                return preferMetal
                    ? CohereTranscriber.isMetalBackend(backend)
                    : backend.lowercased() == "cpu"
            }
        }

        func transcribe(_ request: TranscriptionRequest, cancel: CancelFlag,
                        events: @escaping @Sendable (TranscriptionEvent) -> Void) throws -> TranscriptionResult {
            try cancel.check()
            // Enforce memory headroom before reading/spooling audio so low-memory devices fail cleanly.
            guard CohereMemory.allows(availableBytes: availableMemory(), loaded: false) else {
                throw JobFailure.memory
            }

            let makeVAD: @Sendable () throws -> ([Float]) throws -> Float = {
                guard let detectorURL else {
                    // Fallback when no VAD file is installed on device: mark every frame voiced so the
                    // SpeechGate durationLimit splits long audio deterministically without dropping speech.
                    return { _ in 1.0 }
                }
                return try vadHandleFactory(detectorURL).probability
            }

            let spoolURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("cohere-pcm-\(UUID().uuidString).f32")
            defer { try? FileManager.default.removeItem(at: spoolURL) }

            var decoder: (any CohereDecoding)?
            var inferenceNanoseconds: UInt64 = 0
            func decodeMs() -> Int64 { Int64(inferenceNanoseconds / 1_000_000) }
            struct BackendChanged: Error {}
            /// Set before the model takes its memory. The scan thread reads it. It stays set when the model is given up:
            /// a reading taken just before would pass for a shortage.
            let decoderHeld = Mutex(false)

            let loadDecoder: () throws -> any CohereDecoding = {
                if let existing = decoder { return existing }
                try cancel.check()
                guard CohereMemory.allows(availableBytes: availableMemory(), loaded: false) else {
                    throw JobFailure.memory
                }
                let config = CohereConfig(files, physicalCores: physicalCores, language: nil, preferMetal: preferMetal)
                decoderHeld.withLock { $0 = true }
                do {
                    let loaded = try runtime.makeDecoder(config)
                    decoder = loaded
                    return loaded
                } catch {
                    throw JobFailure.model
                }
            }
            var saidProcessor = false
            let ensureDecoder: () throws -> any CohereDecoding = {
                let active = try loadDecoder()
                // The runtime falls back to the processor when the model does not load on the GPU. Said only once the
                // words need the processor, after the scan: until then the speakers may go on.
                if !saidProcessor, !CohereTranscriber.isMetalBackend(active.selectedBackend) {
                    saidProcessor = true
                    events(.decodingOnProcessor)
                }
                return active
            }

            func recognize(_ samples: [Float], with active: any CohereDecoding) throws -> CohereRecognizedWords {
                let began = nanoTime()
                let recognized = try active.decode(samples, language: nil)
                inferenceNanoseconds += nanoTime() - began
                // A partial result can have text but no timings. Validate it after recovery.
                if !recognized.partial { _ = try CohereWords.decodedWords(recognized) }
                return recognized
            }

            /// Results decoded during the scan that the cache does not hold: partial ones, or a write it refused.
            var uncached: [CohereRawCacheKey: CohereRecognizedWords] = [:]
            /// Placed passages that the draft does not have yet.
            var held: [TranscriptPassage] = []
            var draftBegan = false
            func sendHeld() {
                guard !held.isEmpty else { return }
                events(.passages(held))
                held = []
                draftBegan = true
            }
            func place(_ number: Int, _ words: [Word], waits: Bool) {
                held.append(TranscriptPassage(number: number, words: words))
                if !waits { sendHeld() }
            }

            var spansAhead = 0
            var samplesAhead = 0
            var secondsAhead: TimeInterval = 0
            let earlierIdentities = eligibleCachedIdentities()

            /// Decodes a span the running scan has just closed. False leaves it and the later ones to the pipeline.
            func decodeAhead(_ span: CohereFinal.Span, duration: TimeInterval) throws -> Bool {
                try cancel.check()
                let samples = try SpoolPCMReader(url: spoolURL, totalSamples: span.endSample)
                    .read(span.startSample..<span.endSample)
                let hash = CohereFinal.pcmSHA256(samples)
                func key(_ identity: String) -> CohereRawCacheKey {
                    CohereRawCacheKey(modelIdentity: identity, pcmSha256: hash, sampleCount: samples.count)
                }
                func cached(_ identity: String) -> CohereRecognizedWords? {
                    guard let known = rawCache.get(key(identity)),
                          CohereRawCache.isValid(known, key: key(identity)) else { return nil }
                    return known
                }
                // While an earlier run's results cover every span, the model is not needed.
                var result = decoder == nil && earlierIdentities.count == 1 ? cached(earlierIdentities[0]) : nil
                var fromCache = result != nil
                if !fromCache {
                    // With too little memory beside the scan, the pipeline asks again once the scan is gone.
                    guard decoder != nil || CohereMemory.allows(availableBytes: availableMemory(), loaded: false) else {
                        return false
                    }
                    let loads = decoder == nil
                    let active = try loadDecoder()
                    let identity = CohereTranscriber.cacheIdentity(decoder: active)
                    // Another backend's words are not the final ones: the pipeline decodes those spans again. What is
                    // held from here on is this backend's.
                    if loads, earlierIdentities != [identity] { held = [] }
                    guard CohereTranscriber.isMetalBackend(active.selectedBackend),
                          CohereMemory.allows(availableBytes: availableMemory(), loaded: true) else { return false }
                    if samplesAhead == 0 { events(.progress(done: 0, total: duration)) }
                    result = cached(identity)
                    fromCache = result != nil
                    if result == nil {
                        let recognized = try recognize(samples, with: active)
                        if !recognized.partial { rawCache.set(recognized, for: key(identity)) }
                        if cached(identity) == nil { uncached[key(identity)] = recognized }
                        result = recognized
                    }
                }
                // A partial result may be recovered after the scan; until then the draft goes on without the span.
                if let result, !result.partial {
                    place(spansAhead, CohereFinal.placeWords(raw: result, segment: span, sampleCount: samples.count),
                          waits: fromCache && !draftBegan)
                }
                spansAhead += 1
                samplesAhead += samples.count
                secondsAhead = min(duration, Double(span.endSample) / Double(CohereFinal.rate))
                events(.progress(done: secondsAhead, total: duration))
                return true
            }

            let scan: ScanResult
            let usedCursorResume: Bool
            if let resumed = try tryCursorResume(audioURL: request.url, spoolURL: spoolURL, cancel: cancel) {
                scan = resumed
                usedCursorResume = true
            } else if preferMetal, runtime.usesGPU() {
                scan = try ScanThread.run(
                    scan: { onSpan in
                        try streamSpoolAndScan(
                            audioURL: request.url,
                            spoolURL: spoolURL,
                            makeVAD: makeVAD,
                            decoderHeld: { decoderHeld.withLock { $0 } },
                            onSpan: onSpan,
                            checkCancellation: cancel.check
                        )
                    },
                    decode: { span, duration in
                        do {
                            return try decodeAhead(span, duration: duration)
                        } catch {
                            // Not yet the job's failure: iOS refuses the GPU to an app in the background, which may be
                            // back when the scan ends. The pipeline tries this span again in its turn, with a new
                            // session, as this one may stay broken.
                            decoder = nil
                            return false
                        }
                    }
                )
                usedCursorResume = false
            } else {
                scan = try streamSpoolAndScan(
                    audioURL: request.url,
                    spoolURL: spoolURL,
                    makeVAD: makeVAD,
                    checkCancellation: cancel.check
                )
                usedCursorResume = false
            }
            // After a partial span nothing decoded may have come to send the cached words. With the model loaded they are
            // this run's own; without it the pipeline still has to find out whether they are.
            if decoder != nil { sendHeld() }
            events(.progress(done: secondsAhead, total: scan.duration))

            func executePipeline(scan: ScanResult, identity: String, verifyBackend: Bool) throws -> CohereFinalPipeline.Output {
                // It places every span again, under the same numbers.
                held = []
                let reader = try SpoolPCMReader(url: spoolURL, baseSample: scan.spoolBase, totalSamples: scan.totalSamples)
                let track = CohereFinalPipeline.TrackInput(
                    id: request.url.lastPathComponent,
                    speaker: "",
                    pcmCount: scan.totalSamples,
                    readSlice: { range in try reader.read(range) },
                    precomputedSpans: scan.spans,
                    precomputedSpanPCMHashes: scan.spanPCMHashes,
                    offsetMs: 0,
                    audioEndMs: Int64(scan.totalSamples) * 1000 / Int64(CohereFinal.rate)
                )
                return try CohereFinalPipeline.run(
                    tracks: [track],
                    modelIdentity: identity,
                    makeVAD: makeVAD,
                    decode: { samples in
                        try cancel.check()
                        let active = try ensureDecoder()
                        if verifyBackend, CohereTranscriber.cacheIdentity(decoder: active) != identity {
                            throw BackendChanged()
                        }
                        if !uncached.isEmpty {
                            let key = CohereRawCacheKey(modelIdentity: CohereTranscriber.cacheIdentity(decoder: active),
                                                        pcm: samples)
                            if let known = uncached[key] { return known }
                        }
                        guard CohereMemory.allows(availableBytes: availableMemory(), loaded: true) else {
                            throw JobFailure.memory
                        }
                        return try recognize(samples, with: active)
                    },
                    recoverPartial: { samples, original in
                        let active = try ensureDecoder()
                        let began = nanoTime()
                        defer { inferenceNanoseconds += nanoTime() - began }
                        return try CohereTranscriber.recoverPartial(
                            original, samples: samples, backend: active.selectedBackend,
                            config: CohereConfig(files, physicalCores: physicalCores),
                            makeDecoder: runtime.makeDecoder, availableMemory: availableMemory,
                            checkCancellation: cancel.check
                        )
                    },
                    rawCache: rawCache,
                    languageClassifier: languageClassifier,
                    checkCancellation: cancel.check,
                    onPassage: { number, words, cached in place(number, words, waits: cached) },
                    onProgress: { doneSamples, totalSamples in
                        guard totalSamples > 0 else { return }
                        // Goes on from what was decoded during the scan; its spans pass here again as cache hits.
                        let left = totalSamples - samplesAhead
                        let fraction = left > 0 ? min(1.0, Double(max(0, doneSamples - samplesAhead)) / Double(left)) : 1.0
                        let done = secondsAhead + (scan.duration - secondsAhead) * fraction
                        events(.progress(done: min(done, scan.duration), total: scan.duration))
                    }
                )
            }

            let output: CohereFinalPipeline.Output
            let finalDuration: TimeInterval
            if scan.spans.isEmpty {
                output = try executePipeline(scan: scan, identity: CohereTranscriber.modelIdentity, verifyBackend: false)
                finalDuration = scan.duration
            } else {
                let candidateIdentity: String?
                if let verified = scan.verifiedIdentity {
                    candidateIdentity = verified
                } else {
                    let candidates = eligibleCachedIdentities()
                    candidateIdentity = candidates.count == 1 ? candidates.first : nil
                }
                if let candidate = candidateIdentity {
                    do {
                        output = try executePipeline(scan: scan, identity: candidate, verifyBackend: true)
                        finalDuration = scan.duration
                    } catch is BackendChanged {
                        guard let loaded = decoder else { throw JobFailure.model }
                        let actualIdentity = CohereTranscriber.cacheIdentity(decoder: loaded)
                        if usedCursorResume {
                            // Closed spans were not spooled on the fast path; fall back cleanly to a 0:00 scan
                            // using the loaded-decoder memory threshold since `decoder` is already resident.
                            let coldScan = try streamSpoolAndScan(
                                audioURL: request.url,
                                spoolURL: spoolURL,
                                makeVAD: makeVAD,
                                decoderLoaded: true,
                                checkCancellation: cancel.check
                            )
                            output = try executePipeline(scan: coldScan, identity: actualIdentity, verifyBackend: false)
                            finalDuration = coldScan.duration
                        } else {
                            output = try executePipeline(scan: scan, identity: actualIdentity, verifyBackend: false)
                            finalDuration = scan.duration
                        }
                    }
                } else {
                    let loaded = try ensureDecoder()
                    let actualIdentity = CohereTranscriber.cacheIdentity(decoder: loaded)
                    output = try executePipeline(scan: scan, identity: actualIdentity, verifyBackend: false)
                    finalDuration = scan.duration
                }
            }
            try cancel.check()
            events(.progress(done: finalDuration, total: finalDuration))
            return TranscriptionResult(
                segments: TranscriptSegment.segments(of: output.words),
                segmentation: "cohere-final:\(output.profile.rawValue);fir97-hpf100-silero6.3-gate",
                inferenceMs: decodeMs(),
                speakers: nil,
                reportedLanguage: output.language,
                recognitionProfile: output.profile.rawValue
            )
        }

        /// Attempts to resume directly from a verified recording-time `CohereCursorCheckpoint`, seeking past
        /// already-scanned CAF frames and cached closed spans so Stop only resamples/VADs/decodes the tail.
        /// Returns `nil` for any missing, incompatible, unverified, or cache-incomplete checkpoint so the
        /// caller falls back safely to a cold `0:00` scan.
        private func tryCursorResume(
            audioURL: URL,
            spoolURL: URL,
            cancel: CancelFlag
        ) throws -> ScanResult? {
            guard let detectorURL,
                  let cursor = CohereCursorCheckpoint.load(from: cursorURL),
                  cursor.version == CohereCursorCheckpoint.currentVersion,
                  cursor.source == audioURL.lastPathComponent,
                  cursor.sourceSampleRateHz == 48_000 || cursor.sourceSampleRateHz == 16_000,
                  cursor.sourceFrame > 0,
                  cursor.sourceFrame.isMultiple(of: Int64(cursor.sourceSampleRateHz)),
                  cursor.gate.valid(at: cursor.processedSamples),
                  cursor.retainedBase == cursor.gate.retainedStart,
                  cursor.decodedRetainedPCM() != nil,
                  let closedSpans = CohereClosedSpanLog.readPrefix(
                      from: spansURL,
                      count: cursor.closedSpanCount,
                      byteLength: cursor.closedSpansByteLength
                  ),
                  CohereCursorCheckpoint.hasValidSpans(closedSpans, processedSamples: cursor.processedSamples) else {
                return nil
            }

            // If closed spans exist, every single one must already be valid in `rawCache` under a unique
            // eligible backend identity; otherwise fall back to 0:00 so cold decode stays authoritative.
            let verifiedIdentity: String?
            if closedSpans.isEmpty {
                verifiedIdentity = nil
            } else {
                let candidates = eligibleCachedIdentities()
                guard candidates.count == 1, let candidate = candidates.first else { return nil }
                for span in closedSpans {
                    let key = CohereRawCacheKey(
                        modelIdentity: candidate,
                        pcmSha256: span.pcmSha256,
                        sampleCount: span.endSample - span.startSample
                    )
                    guard let cached = rawCache.get(key), CohereRawCache.isValid(cached, key: key) else {
                        return nil
                    }
                }
                verifiedIdentity = candidate
            }

            // Verify CAF prefix SHA-256 over all source frames that contributed to the checkpoint state.
            let lookahead = cursor.sourceSampleRateHz == 48_000 ? Int(LiveCAFReader.firLookaheadFrames) : 0
            let minRequired = CommittedPrefix.minRequiredCafSourceFrames(
                consumed16kSamples: UInt64(cursor.processedSamples),
                sourceSampleRateHz: cursor.sourceSampleRateHz,
                resamplerLookaheadFrames: lookahead
            )
            guard cursor.committedFrames >= max(UInt64(cursor.sourceFrame), minRequired) else { return nil }
            guard let cafReader = try? LiveCAFReader(url: audioURL) else { return nil }
            defer { cafReader.close() }
            guard cafReader.sampleRate == cursor.sourceSampleRateHz,
                  let available = try? cafReader.availableFrames(),
                  available >= cursor.committedFrames else { return nil }
            let actualPrefixSha: String
            do {
                actualPrefixSha = try cafReader.prefixSHA256(committedFrames: cursor.committedFrames,
                                                             isCancelled: { cancel.isSet })
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return nil
            }
            guard actualPrefixSha == cursor.prefixSha256 else { return nil }

            let vadHandle = try vadHandleFactory(detectorURL)
            guard vadHandle.identity == cursor.vadModelIdentity,
                  let restoreVAD = vadHandle.restore else { return nil }

            guard let reader = try? WhistleAudioReader(url: audioURL, position: cursor.sourceFrame,
                                                       onRead: onAudioRead, checkCancellation: cancel.check),
                  reader.rate == cursor.sourceSampleRateHz,
                  reader.length >= cursor.sourceFrame else { return nil }
            let inputCount = reader.inputFrames(through: cursor.sourceFrame)
            let expected = reader.rate == 16_000 ? inputCount : max(0, (inputCount - 49) / 3 + 1)
            guard inputCount == Int(cursor.sourceFrame), cursor.processedSamples == expected else { return nil }

            var resampler: WhistleResampler
            do {
                resampler = try WhistleResampler(rate: reader.rate)
                try resampler.restore(cursor.fir, inputCount: inputCount, outputCount: cursor.processedSamples)
                try restoreVAD(cursor.vad)
            } catch {
                return nil
            }

            FileManager.default.createFile(atPath: spoolURL.path, contents: nil)
            let handle = try FileHandle(forWritingTo: spoolURL)
            defer { try? handle.close() }
            if !cursor.retainedPCM.isEmpty {
                try handle.write(contentsOf: cursor.retainedPCM)
            }

            var gate = cursor.gate
            var tailSegments: [WhistleSegment] = []
            var totalSamples = cursor.processedSamples

            func processBlock(_ block: [Float]) throws {
                guard !block.isEmpty else { return }
                let bytes = block.withUnsafeBytes { Data($0) }
                try handle.write(contentsOf: bytes)
                totalSamples += block.count
                tailSegments.append(contentsOf: try gate.feed(block, probability: vadHandle.probability))
            }

            while let block = try reader.next() {
                try cancel.check()
                guard CohereMemory.allows(availableBytes: availableMemory(), loaded: false) else {
                    throw JobFailure.memory
                }
                let resampled = resampler.feed(block, final: false)
                try processBlock(resampled)
            }
            try cancel.check()
            let tail = resampler.feed([], final: true)
            try processBlock(tail)
            tailSegments.append(contentsOf: gate.flush())

            var spans: [CohereFinal.Span] = []
            spans.reserveCapacity(closedSpans.count + tailSegments.count)
            var spanHashes: [String?] = []
            spanHashes.reserveCapacity(closedSpans.count + tailSegments.count)
            for closed in closedSpans {
                spans.append(CohereFinal.Span(startSample: closed.startSample, endSample: closed.endSample, reason: closed.reason))
                spanHashes.append(closed.pcmSha256)
            }
            for seg in tailSegments {
                spans.append(CohereFinal.Span(startSample: seg.startSample, endSample: seg.endSample, reason: seg.reason))
                spanHashes.append(nil)
            }
            let duration = max(reader.duration, Double(totalSamples) / Double(CohereFinal.rate))
            return ScanResult(
                totalSamples: totalSamples,
                duration: duration,
                spans: spans,
                spanPCMHashes: spanHashes,
                spoolBase: cursor.retainedBase,
                verifiedIdentity: verifiedIdentity
            )
        }

        /// Streams canonical 16 kHz mono float32 PCM in 1-second blocks through `WhistleAudioReader` +
        /// `WhistleResampler` (exact GNOME centred FIR97) into `spoolURL` while feeding `WhistleSpeechGate`
        /// block-by-block. Peak RAM is O(1) regardless of recording length.
        ///
        /// `onSpan` gets each span closed before the end of the audio, with the recording's duration, once its PCM is in
        /// the spool. While `decoderHeld`, another thread is loading or using the model and checks the memory itself.
        private func streamSpoolAndScan(
            audioURL: URL,
            spoolURL: URL,
            makeVAD: () throws -> ([Float]) throws -> Float,
            decoderLoaded: Bool = false,
            decoderHeld: () -> Bool = { false },
            onSpan: (CohereFinal.Span, TimeInterval) -> Void = { _, _ in },
            checkCancellation: () throws -> Void
        ) throws -> ScanResult {
            let reader: WhistleAudioReader
            do {
                reader = try WhistleAudioReader(url: audioURL, position: 0, onRead: onAudioRead, checkCancellation: checkCancellation)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as TranscriptionError {
                throw error
            } catch {
                throw TranscriptionError.failed(.open)
            }
            var resampler: WhistleResampler
            do {
                resampler = try WhistleResampler(rate: reader.rate)
            } catch {
                throw TranscriptionError.failed(.audio)
            }

            FileManager.default.createFile(atPath: spoolURL.path, contents: nil)
            let handle = try FileHandle(forWritingTo: spoolURL)
            defer { try? handle.close() }

            let probability = try makeVAD()
            var gate = WhistleSpeechGate()
            var spans: [CohereFinal.Span] = []
            var totalSamples = 0

            func processBlock(_ block: [Float]) throws {
                guard !block.isEmpty else { return }
                let bytes = block.withUnsafeBytes { Data($0) }
                try handle.write(contentsOf: bytes)
                totalSamples += block.count
                for segment in try gate.feed(block, probability: probability) {
                    let span = Self.span(segment)
                    spans.append(span)
                    onSpan(span, reader.duration)
                }
            }

            while let block = try reader.next() {
                try checkCancellation()
                // The memory is read before the flag: a reading lowered by the model finds the flag set.
                guard CohereMemory.allows(availableBytes: availableMemory(), loaded: decoderLoaded) || decoderHeld() else {
                    throw JobFailure.memory
                }
                let resampled = resampler.feed(block, final: false)
                try processBlock(resampled)
            }
            try checkCancellation()
            let tail = resampler.feed([], final: true)
            try processBlock(tail)
            spans.append(contentsOf: gate.flush().map(Self.span))
            let duration = max(reader.duration, Double(totalSamples) / Double(CohereFinal.rate))
            return ScanResult(
                totalSamples: totalSamples,
                duration: duration,
                spans: spans,
                spanPCMHashes: nil,
                spoolBase: 0,
                verifiedIdentity: nil
            )
        }

        private static func span(_ segment: WhistleSegment) -> CohereFinal.Span {
            CohereFinal.Span(startSample: segment.startSample, endSample: segment.endSample, reason: segment.reason)
        }
    }

    /// Bounded random-access reader over the temporary canonical 16 kHz float32 PCM spool file.
    private final class SpoolPCMReader: @unchecked Sendable {
        private let handle: FileHandle
        private let baseSample: Int
        private let totalSamples: Int

        init(url: URL, baseSample: Int = 0, totalSamples: Int) throws {
            self.handle = try FileHandle(forReadingFrom: url)
            self.baseSample = baseSample
            self.totalSamples = totalSamples
        }

        func read(_ range: Range<Int>) throws -> [Float] {
            let lower = max(0, min(range.lowerBound, totalSamples))
            let upper = max(lower, min(range.upperBound, totalSamples))
            let count = upper - lower
            guard count > 0 else { return [] }
            guard lower >= baseSample else { throw TranscriptionError.failed(.open) }
            try handle.seek(toOffset: UInt64(lower - baseSample) * UInt64(MemoryLayout<Float>.stride))
            let byteCount = count * MemoryLayout<Float>.stride
            guard let data = try handle.read(upToCount: byteCount), data.count == byteCount else {
                throw TranscriptionError.failed(.open)
            }
            var out = [Float](repeating: 0, count: count)
            _ = out.withUnsafeMutableBytes { data.copyBytes(to: $0) }
            return out
        }

        deinit {
            try? handle.close()
        }
    }
}
