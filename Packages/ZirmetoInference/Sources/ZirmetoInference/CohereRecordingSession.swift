import Foundation
import Synchronization
import ZirmetoCore
import ZirmetoEngine
import ZirmetoNotebook
import ZirmetoWhistle

/// Internal handle over Silero VAD (`WhistleVAD`) supporting state save/restore for Cohere cursor persistence.
struct CohereVADHandle: @unchecked Sendable {
    var identity: String
    var probability: ([Float]) throws -> Float
    var state: (() -> WhistleVAD.State)?
    var restore: ((WhistleVAD.State) throws -> Void)?

    static func live(modelURL: URL) throws -> CohereVADHandle {
        let detector = try WhistleVAD(model: modelURL)
        return CohereVADHandle(
            identity: WhistleVAD.modelSHA256,
            probability: { try detector.probability($0) },
            state: { detector.state },
            restore: { try detector.restore($0) }
        )
    }

    static func stateless(probability: @escaping ([Float]) throws -> Float, identity: String = "stateless") -> CohereVADHandle {
        CohereVADHandle(identity: identity, probability: probability, state: nil, restore: nil)
    }
}

/// Persisted Cohere recording-time VAD, resampler, speech-gate and closed-span cursor checkpoint
/// (`work/cohere-cursor.plist`), mirroring `WhistlePipelineState` and Android `#398`.
///
/// When Stop verifies the CAF prefix SHA-256 and every `closedSpan` hits in `work/cohere-raw-cache.jsonl`,
/// `CohereTranscriber` seeks directly to `sourceFrame` and only resamples/VADs/decodes the tail.
struct CohereCursorCheckpoint: Codable, Sendable {
    static let currentVersion = 1
    static let filename = "cohere-cursor.plist"
    static let maximumRetainedSamples = 240_128 + 16_000 + 5_120
    static let maximumBytes = 2 << 20

    struct ClosedSpan: Codable, Equatable, Sendable {
        let startSample: Int
        let endSample: Int
        let reason: String
        let pcmSha256: String
    }

    let version: Int
    let source: String
    let sourceSampleRateHz: Int
    let sourceFrame: Int64
    let committedFrames: UInt64
    let prefixSha256: String
    let vadModelIdentity: String
    let processedSamples: Int
    let gate: WhistleSpeechGate
    let fir: WhistleResampler.State
    let vad: WhistleVAD.State
    let retainedBase: Int
    let retainedPCM: Data
    let closedSpans: [ClosedSpan]

    static func defaultURL(forAudioURL audioURL: URL) -> URL {
        audioURL.deletingLastPathComponent()
            .appendingPathComponent(CheckpointFiles.directoryName, isDirectory: true)
            .appendingPathComponent(filename)
    }

    static func hasData(at url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize else { return false }
        return (1...maximumBytes).contains(size)
    }

    func save(to url: URL) throws {
        let folder = url.deletingLastPathComponent()
        let fm = FileManager.default
        let protection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        if !fm.fileExists(atPath: folder.path) {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: protection)
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(self)
        guard data.count <= Self.maximumBytes else { throw TranscriptionError.failed(.audio) }
        let temporary = folder.appendingPathComponent(url.lastPathComponent + ".tmp")
        try DurableFile.writeSynced(data, to: temporary)
        try? fm.setAttributes(protection, ofItemAtPath: temporary.path)
        try DurableFile.rename(temporary, to: url)
        try? fm.setAttributes(protection, ofItemAtPath: url.path)
        DurableFile.syncDirectory(folder)
    }

    static func load(from url: URL) -> CohereCursorCheckpoint? {
        guard hasData(at: url), let data = try? Data(contentsOf: url) else { return nil }
        return try? PropertyListDecoder().decode(CohereCursorCheckpoint.self, from: data)
    }

    func decodedRetainedPCM() -> [Float]? {
        let sampleCount = processedSamples - retainedBase
        guard sampleCount >= 0,
              sampleCount <= Self.maximumRetainedSamples,
              retainedPCM.count == sampleCount * MemoryLayout<Float>.stride else {
            return nil
        }
        var samples = [Float](repeating: 0, count: sampleCount)
        _ = samples.withUnsafeMutableBytes { retainedPCM.copyBytes(to: $0) }
        guard samples.allSatisfy(\.isFinite) else { return nil }
        return samples
    }

    func hasValidSpans() -> Bool {
        var previousEnd = 0
        for span in closedSpans {
            guard span.startSample >= 0,
                  span.endSample > span.startSample,
                  span.endSample <= processedSamples,
                  span.endSample - span.startSample <= 240_128,
                  span.startSample >= previousEnd || span.endSample >= previousEnd,
                  span.pcmSha256.count == 64 else {
                return false
            }
            previousEnd = span.endSample
        }
        return true
    }
}

/// One pass over a growing CAF. Persists completed raw recognition keyed on exact audio (`cohere-raw-cache.jsonl`)
/// and exports consistent resampler/VAD/speech-gate snapshots at whole-second boundaries so Stop (and resume after
/// pause/yield) can seek past verified closed spans without re-scanning from 0:00.
final class CohereRecordingSession {
    struct Snapshot: Sendable {
        let inputFrames: Int
        let processedSamples: Int
        let gate: WhistleSpeechGate
        let fir: WhistleResampler.State
        let vad: WhistleVAD.State
        let vadModelIdentity: String
        let retainedBase: Int
        let retainedPCM: Data
        let closedSpans: [CohereCursorCheckpoint.ClosedSpan]
    }

    private var resampler: WhistleResampler
    private let vad: CohereVADHandle
    private var gate = WhistleSpeechGate()
    private var retained: [Float] = []
    private var base = 0
    private var inputFrames = 0
    private var totalSamples = 0
    private var closedSpans: [CohereCursorCheckpoint.ClosedSpan] = []
    private let cache: any CohereRawCaching
    private let modelIdentity: String
    private let makeDecoder: () throws -> any CohereDecoding
    private var decoder: (any CohereDecoding)?
    private(set) var hasDecoded = false

    init(rate: Int, vad: CohereVADHandle, cache: any CohereRawCaching,
         modelIdentity: String, makeDecoder: @escaping () throws -> any CohereDecoding,
         restored: CohereCursorCheckpoint? = nil) throws {
        resampler = try WhistleResampler(rate: rate)
        self.vad = vad
        self.cache = cache
        self.modelIdentity = modelIdentity
        self.makeDecoder = makeDecoder
        if let restored {
            try restore(from: restored, rate: rate)
        }
    }

    convenience init(rate: Int, probability: @escaping ([Float]) throws -> Float, cache: any CohereRawCaching,
                     modelIdentity: String, makeDecoder: @escaping () throws -> any CohereDecoding) throws {
        try self.init(rate: rate, vad: .stateless(probability: probability), cache: cache,
                      modelIdentity: modelIdentity, makeDecoder: makeDecoder)
    }

    var loaded: Bool { decoder != nil }

    private func restore(from checkpoint: CohereCursorCheckpoint, rate: Int) throws {
        guard checkpoint.version == CohereCursorCheckpoint.currentVersion,
              checkpoint.sourceSampleRateHz == rate,
              checkpoint.vadModelIdentity == vad.identity,
              let restoreVAD = vad.restore,
              checkpoint.sourceFrame >= 0,
              checkpoint.gate.valid(at: checkpoint.processedSamples),
              checkpoint.retainedBase == checkpoint.gate.retainedStart,
              checkpoint.hasValidSpans(),
              let restoredRetained = checkpoint.decodedRetainedPCM() else {
            throw TranscriptionError.failed(.checkpointMismatch)
        }
        let frames = Int(checkpoint.sourceFrame)
        let expected = rate == 16_000 ? frames : max(0, (frames - 49) / 3 + 1)
        guard checkpoint.processedSamples == expected else {
            throw TranscriptionError.failed(.checkpointMismatch)
        }
        try resampler.restore(checkpoint.fir, inputCount: frames, outputCount: checkpoint.processedSamples)
        try restoreVAD(checkpoint.vad)
        gate = checkpoint.gate
        retained = restoredRetained
        base = checkpoint.retainedBase
        inputFrames = frames
        totalSamples = checkpoint.processedSamples
        closedSpans = checkpoint.closedSpans
    }

    func snapshot() -> Snapshot? {
        guard let vadState = vad.state?(),
              base == gate.retainedStart,
              totalSamples - base == retained.count else {
            return nil
        }
        return Snapshot(
            inputFrames: inputFrames,
            processedSamples: totalSamples,
            gate: gate,
            fir: resampler.state,
            vad: vadState,
            vadModelIdentity: vad.identity,
            retainedBase: base,
            retainedPCM: retained.withUnsafeBufferPointer { Data(buffer: $0) },
            closedSpans: closedSpans
        )
    }

    /// Return only newly closed words. Neither temporary lack of input nor teardown flushes the gate or FIR.
    func consume(_ frames: [Float], check: (Bool) throws -> Void) throws -> [DraftWord] {
        try check(loaded)
        inputFrames += frames.count
        let pcm = resampler.feed(frames, final: false)
        guard pcm.allSatisfy(\.isFinite) else { throw TranscriptionError.failed(.audio) }
        retained.append(contentsOf: pcm)
        totalSamples += pcm.count
        let spans = try gate.feed(pcm) { samples in
            try check(loaded)
            return try vad.probability(samples)
        }
        var added: [DraftWord] = []
        for boundary in spans {
            try check(loaded)
            let first = boundary.startSample - base
            let last = boundary.endSample - base
            guard first >= 0, last > first, last <= retained.count, last - first <= 240_128 else {
                throw TranscriptionError.failed(.audio)
            }
            // Silero applies the high-pass only to its own input. Decode the pristine FIR samples.
            let slice = Array(retained[first..<last])
            let pcmSha256 = CohereFinal.pcmSHA256(slice)
            closedSpans.append(.init(
                startSample: boundary.startSample,
                endSample: boundary.endSample,
                reason: boundary.reason,
                pcmSha256: pcmSha256
            ))
            // Until the first closed phrase there is no need to open a model.
            // Never assume a Metal preference means Metal actually loaded.
            if decoder == nil {
                try check(false)
                decoder = try makeDecoder()
            }
            try check(true)
            guard let decoder else { throw JobFailure.model }
            let identity = CohereTranscriber.cacheIdentity(modelIdentity, decoder: decoder)
            let key = CohereRawCacheKey(modelIdentity: identity, pcmSha256: pcmSha256, sampleCount: slice.count)
            let raw: CohereRecognizedWords
            if let cached = cache.get(key), CohereRawCache.isValid(cached, key: key) {
                raw = cached
            } else {
                try check(true)
                raw = try decoder.decode(slice, language: nil)
                hasDecoded = true
                try check(true)
                guard CohereRawCache.isValid(raw, key: key) else { continue }
                cache.set(raw, for: key)
            }
            let span = CohereFinal.Span(startSample: boundary.startSample, endSample: boundary.endSample, reason: boundary.reason)
            let words = CohereFinal.placeWords(raw: raw, segment: span, sampleCount: slice.count)
            added.append(contentsOf: words.map { DraftWord(speaker: "", startMs: $0.startMs, endMs: $0.endMs, text: $0.text) })
        }
        let discard = gate.retainedStart - base
        guard discard >= 0, discard <= retained.count else { throw TranscriptionError.failed(.audio) }
        retained.removeFirst(discard)
        base += discard
        // Maximum span, one partial detector frame and the gate's preroll.
        guard retained.count <= 240_128 + 512 + 5_120 else { throw TranscriptionError.failed(.audio) }
        return added
    }
}

/// The native detector, decoder and their destruction stay on one utility thread. Cancellation only sets a
/// flag and wakes the reader, so capture never needs to take this lock or wait for a decoder on its thread.
final class CohereRecordingWorker: Sendable {
    private let session = Mutex<CohereRecordingSession?>(nil)

    struct Step: Sendable {
        let words: [DraftWord]
        let loaded: Bool
        let decoded: Bool
        let snapshot: CohereRecordingSession.Snapshot?
    }

    func consume(_ frames: [Float],
                 captureSnapshot: Bool = false,
                 start: @escaping @Sendable () throws -> CohereRecordingSession,
                 check: @escaping @Sendable (Bool) throws -> Void) async throws -> Step {
        try await InferenceThread.recording.run { [self] in
            try session.withLock { state in
                if state == nil {
                    try check(false)
                    state = try start()
                }
                guard let state else { throw JobFailure.model }
                let words = try state.consume(frames, check: check)
                let snap = captureSnapshot ? state.snapshot() : nil
                return Step(words: words, loaded: state.loaded, decoded: state.hasDecoded, snapshot: snap)
            }
        }
    }

    func close() async {
        _ = try? await InferenceThread.recording.run { [self] in session.withLock { $0 = nil } }
    }
}
