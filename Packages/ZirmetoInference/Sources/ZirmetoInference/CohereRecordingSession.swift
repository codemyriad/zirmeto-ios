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

/// Append-only JSONL sidecar (`work/cohere-spans.jsonl`) persisting Cohere closed-span metadata in O(1) per span
/// (O(N) total across arbitrarily long recordings). `CohereCursorCheckpoint` commits an exact `(closedSpanCount,
/// closedSpansByteLength)` prefix so Stop only reads the committed spans and ignores any uncommitted trailing bytes.
final class CohereClosedSpanLog: @unchecked Sendable {
    static let filename = "cohere-spans.jsonl"
    static let maximumBytes: UInt64 = 16 << 20

    static func defaultURL(forAudioURL audioURL: URL) -> URL {
        audioURL.deletingLastPathComponent()
            .appendingPathComponent(CheckpointFiles.directoryName, isDirectory: true)
            .appendingPathComponent(filename)
    }

    let fileURL: URL
    private let encoder = JSONEncoder()
    /// Byte offset after each appended span: `offsets[i]` is the file byte length after `i` spans (`offsets[0] == 0`).
    private var offsets: [UInt64] = [0]
    private(set) var totalBytesWritten: UInt64 = 0

    init(fileURL: URL, initialCount: Int = 0, initialByteLength: UInt64 = 0) {
        self.fileURL = fileURL
        if initialCount == 0 && initialByteLength == 0 {
            try? FileManager.default.removeItem(at: fileURL)
        } else {
            // Preserve the exact committed prefix when resuming after a mid-recording pause/yield.
            if let handle = try? FileHandle(forUpdating: fileURL) {
                defer { try? handle.close() }
                try? handle.truncate(atOffset: initialByteLength)
            }
            offsets = Array(repeating: initialByteLength, count: initialCount + 1)
            offsets[0] = 0
        }
    }

    var count: Int { offsets.count - 1 }

    func byteLength(forCount spanCount: Int) -> UInt64? {
        guard spanCount >= 0, spanCount < offsets.count else { return nil }
        return offsets[spanCount]
    }

    /// Appends `spans` in O(spans.count) without re-reading or re-serializing earlier spans.
    /// Returns false if appending would exceed `maximumBytes` or fail I/O.
    @discardableResult
    func append(_ spans: [CohereCursorCheckpoint.ClosedSpan]) -> Bool {
        guard !spans.isEmpty else { return true }
        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        let protection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        if !fm.fileExists(atPath: dir.path) {
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: protection)
            } catch {
                return false
            }
        }
        if !fm.fileExists(atPath: fileURL.path) {
            guard fm.createFile(atPath: fileURL.path, contents: nil, attributes: protection) else { return false }
        }
        guard let handle = try? FileHandle(forUpdating: fileURL) else { return false }
        defer { try? handle.close() }
        do {
            var currentOffset = try handle.seekToEnd()
            var batch = Data()
            var newOffsets: [UInt64] = []
            newOffsets.reserveCapacity(spans.count)
            for span in spans {
                var line = try encoder.encode(span)
                line.append(UInt8(ascii: "\n"))
                guard currentOffset + UInt64(line.count) <= Self.maximumBytes else { return false }
                batch.append(line)
                currentOffset += UInt64(line.count)
                newOffsets.append(currentOffset)
            }
            try handle.write(contentsOf: batch)
            totalBytesWritten += UInt64(batch.count)
            offsets.append(contentsOf: newOffsets)
            return true
        } catch {
            return false
        }
    }

    /// Reads exactly `count` spans from bytes `0..<byteLength` of `url`. Returns `nil` if the file is missing,
    /// truncated, corrupt, or has a different span count than committed.
    static func readPrefix(from url: URL, count: Int, byteLength: UInt64) -> [CohereCursorCheckpoint.ClosedSpan]? {
        if count == 0 {
            return byteLength == 0 ? [] : nil
        }
        guard count > 0, byteLength > 0, byteLength <= Self.maximumBytes else { return nil }
        // Each encoded JSONL `ClosedSpan` line includes a 64-byte hex SHA-256 plus JSON framing (> 64 bytes).
        // Reject impossible counts before reading or allocating so a corrupt cursor can never OOM.
        guard UInt64(count) <= byteLength / 64 else { return nil }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: Int(byteLength)),
              UInt64(data.count) == byteLength else {
            return nil
        }
        let decoder = JSONDecoder()
        let newline = UInt8(ascii: "\n")
        var spans: [CohereCursorCheckpoint.ClosedSpan] = []
        var start = data.startIndex
        while start < data.endIndex {
            let end = data[start...].firstIndex(of: newline) ?? data.endIndex
            if end > start {
                guard let span = try? decoder.decode(CohereCursorCheckpoint.ClosedSpan.self, from: data[start..<end]) else {
                    return nil
                }
                spans.append(span)
                if spans.count > count { return nil }
            }
            start = end < data.endIndex ? data.index(after: end) : data.endIndex
        }
        return spans.count == count ? spans : nil
    }
}

/// Persisted Cohere recording-time VAD, resampler, speech-gate and closed-span cursor checkpoint
/// (`work/cohere-cursor.plist`), mirroring `WhistlePipelineState` and Android `#398`.
///
/// The plist holds strictly O(1) bounded DSP state plus the committed prefix `(closedSpanCount,
/// closedSpansByteLength)` into the append-only `work/cohere-spans.jsonl` sidecar, so checkpoint writes stay
/// O(1) per checkpoint and O(N) overall on arbitrarily long recordings.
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
    let closedSpanCount: Int
    let closedSpansByteLength: UInt64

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

    @discardableResult
    func save(to url: URL) throws -> Int {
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
        return data.count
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

    static func hasValidSpans(_ spans: [ClosedSpan], processedSamples: Int) -> Bool {
        var previousEnd = 0
        for span in spans {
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

    static func expectedProcessedSamples(sourceFrame: Int64, sampleRateHz: Int) -> Int {
        let frames = Int(sourceFrame)
        return sampleRateHz == 16_000 ? frames : max(0, (frames - 49) / 3 + 1)
    }

    struct ValidatedResume {
        let cursor: CohereCursorCheckpoint
        let closedSpans: [ClosedSpan]
        let verifiedIdentity: String?
        let cachedEntries: [CohereRecognizedWords]
        let prefixHasher: LiveCAFReader.IncrementalPrefixHasher
        let vadHandle: CohereVADHandle
    }

    /// Validates a recording-time cursor checkpoint end-to-end against its header/geometry, expected
    /// resampled sample count, closed-span log, raw-recognition cache backend eligibility, CAF prefix
    /// SHA-256, and VAD handle identity/restore capability. Returns `nil` for any missing, incompatible,
    /// unverified, or cache-incomplete checkpoint so callers fall back safely to a cold `0:00` scan.
    static func validateResume(
        cursorURL: URL,
        spansURL: URL,
        audioURL: URL,
        cafReader: LiveCAFReader? = nil,
        rawCache: any CohereRawCaching,
        preferMetal: Bool,
        makeVADHandle: () throws -> CohereVADHandle?,
        isCancelled: () -> Bool = { false }
    ) throws -> ValidatedResume? {
        guard let cursor = load(from: cursorURL),
              cursor.version == currentVersion,
              cursor.source == audioURL.lastPathComponent,
              cursor.sourceSampleRateHz == 48_000 || cursor.sourceSampleRateHz == 16_000,
              cursor.sourceFrame > 0,
              cursor.sourceFrame.isMultiple(of: Int64(cursor.sourceSampleRateHz)),
              cursor.processedSamples == expectedProcessedSamples(
                  sourceFrame: cursor.sourceFrame,
                  sampleRateHz: cursor.sourceSampleRateHz
              ),
              cursor.gate.valid(at: cursor.processedSamples),
              cursor.retainedBase == cursor.gate.retainedStart,
              cursor.decodedRetainedPCM() != nil,
              let closedSpans = CohereClosedSpanLog.readPrefix(
                  from: spansURL,
                  count: cursor.closedSpanCount,
                  byteLength: cursor.closedSpansByteLength
              ),
              hasValidSpans(closedSpans, processedSamples: cursor.processedSamples) else {
            return nil
        }

        if let cafReader, cafReader.sampleRate != cursor.sourceSampleRateHz {
            return nil
        }

        // If closed spans exist, every single one must already be valid in `rawCache` under a unique
        // eligible backend identity; otherwise fall back to 0:00 so cold decode stays authoritative.
        let verifiedIdentity: String?
        var cachedEntries: [CohereRecognizedWords] = []
        if closedSpans.isEmpty {
            verifiedIdentity = nil
        } else {
            let candidates = CohereTranscriber.eligibleCachedIdentities(in: rawCache, preferMetal: preferMetal)
            guard candidates.count == 1, let candidate = candidates.first else { return nil }
            cachedEntries.reserveCapacity(closedSpans.count)
            for span in closedSpans {
                let key = CohereRawCacheKey(
                    modelIdentity: candidate,
                    pcmSha256: span.pcmSha256,
                    sampleCount: span.endSample - span.startSample
                )
                guard let cached = rawCache.get(key), CohereRawCache.isValid(cached, key: key) else {
                    return nil
                }
                cachedEntries.append(cached)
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

        let ownedReader: LiveCAFReader?
        let reader: LiveCAFReader
        if let cafReader {
            ownedReader = nil
            reader = cafReader
        } else {
            guard let opened = try? LiveCAFReader(url: audioURL) else { return nil }
            ownedReader = opened
            reader = opened
        }
        defer { ownedReader?.close() }

        guard reader.sampleRate == cursor.sourceSampleRateHz,
              let available = try? reader.availableFrames(),
              available >= cursor.committedFrames else {
            return nil
        }

        var prefixHasher = LiveCAFReader.IncrementalPrefixHasher()
        let actualPrefixSha: String
        do {
            actualPrefixSha = try prefixHasher.advance(
                to: cursor.committedFrames,
                using: reader,
                isCancelled: isCancelled
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
        guard actualPrefixSha == cursor.prefixSha256 else { return nil }

        guard let vadHandle = try makeVADHandle(),
              vadHandle.identity == cursor.vadModelIdentity,
              vadHandle.restore != nil else {
            return nil
        }

        return ValidatedResume(
            cursor: cursor,
            closedSpans: closedSpans,
            verifiedIdentity: verifiedIdentity,
            cachedEntries: cachedEntries,
            prefixHasher: prefixHasher,
            vadHandle: vadHandle
        )
    }
}

/// One pass over a growing CAF. Persists completed raw recognition keyed on exact audio (`cohere-raw-cache.jsonl`)
/// and exports O(1)-bounded resampler/VAD/speech-gate snapshots at whole-second boundaries so Stop (and resume
/// after pause/yield) can seek past verified closed spans without re-scanning from 0:00.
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
        let closedSpanCount: Int
    }

    private var resampler: WhistleResampler
    private let vad: CohereVADHandle
    private var gate = WhistleSpeechGate()
    var samplesUntilPossibleClose: Int? { gate.samplesUntilPossibleClose }
    private var retained: [Float] = []
    private var base = 0
    private var inputFrames = 0
    private var totalSamples = 0
    private var closedSpanCount = 0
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

    /// A preference for Metal does not mean that it loaded.
    var onGPU: Bool {
        guard let decoder else { return false }
        return CohereTranscriber.isMetalBackend(decoder.selectedBackend)
    }

    private func restore(from checkpoint: CohereCursorCheckpoint, rate: Int) throws {
        guard checkpoint.version == CohereCursorCheckpoint.currentVersion,
              checkpoint.sourceSampleRateHz == rate,
              checkpoint.vadModelIdentity == vad.identity,
              let restoreVAD = vad.restore,
              checkpoint.sourceFrame >= 0,
              checkpoint.closedSpanCount >= 0,
              checkpoint.gate.valid(at: checkpoint.processedSamples),
              checkpoint.retainedBase == checkpoint.gate.retainedStart,
              let restoredRetained = checkpoint.decodedRetainedPCM() else {
            throw TranscriptionError.failed(.checkpointMismatch)
        }
        let frames = Int(checkpoint.sourceFrame)
        let expected = CohereCursorCheckpoint.expectedProcessedSamples(
            sourceFrame: checkpoint.sourceFrame,
            sampleRateHz: rate
        )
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
        closedSpanCount = checkpoint.closedSpanCount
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
            closedSpanCount: closedSpanCount
        )
    }

    /// Return only newly closed words. Neither temporary lack of input nor teardown flushes the gate or FIR.
    func consume(_ frames: [Float], check: (Bool) throws -> Void) throws -> [DraftWord] {
        try consumeWithSpans(frames, check: check).words
    }

    /// Return newly closed words and newly closed span descriptors. Neither temporary lack of input nor
    /// teardown flushes the gate or FIR.
    func consumeWithSpans(_ frames: [Float], keepPhraseAtStop: () -> Bool = { false },
                          check: (Bool) throws -> Void) throws
        -> (words: [DraftWord], closedSpans: [CohereCursorCheckpoint.ClosedSpan]) {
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
        var newClosed: [CohereCursorCheckpoint.ClosedSpan] = []
        newClosed.reserveCapacity(spans.count)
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
            newClosed.append(.init(
                startSample: boundary.startSample,
                endSample: boundary.endSample,
                reason: boundary.reason,
                pcmSha256: pcmSha256
            ))
            closedSpanCount += 1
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
                do {
                    try check(true)
                } catch is CancellationError {
                    // Stop already waited for this decode. A complete result is useful only
                    // for these exact samples and backend. Never publish it or advance the cursor.
                    if keepPhraseAtStop(), CohereRawCache.isValid(raw, key: key) { cache.set(raw, for: key) }
                    throw CancellationError()
                }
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
        return (added, newClosed)
    }
}

/// The native detector, decoder and their destruction stay on one utility thread. Cancellation only sets a
/// flag and wakes the reader, so capture never needs to take this lock or wait for a decoder on its thread.
final class CohereRecordingWorker: Sendable {
    private let session = Mutex<CohereRecordingSession?>(nil)

    struct Step: Sendable {
        let words: [DraftWord]
        let closedSpans: [CohereCursorCheckpoint.ClosedSpan]
        let loaded: Bool
        let onGPU: Bool
        let decoded: Bool
        let samplesUntilPossibleClose: Int?
        let snapshot: CohereRecordingSession.Snapshot?
    }

    func prime(start: @escaping @Sendable () throws -> CohereRecordingSession) async throws {
        try await InferenceThread.recording.run { [self] in
            try session.withLock { state in
                state = try start()
            }
        }
    }

    func consume(_ frames: [Float],
                 captureSnapshot: Bool = false,
                 start: @escaping @Sendable () throws -> CohereRecordingSession,
                 keepPhraseAtStop: @escaping @Sendable () -> Bool,
                 check: @escaping @Sendable (Bool) throws -> Void) async throws -> Step {
        try await InferenceThread.recording.run { [self] in
            try session.withLock { state in
                if state == nil {
                    try check(false)
                    state = try start()
                }
                guard let state else { throw JobFailure.model }
                let (words, closedSpans) = try state.consumeWithSpans(frames, keepPhraseAtStop: keepPhraseAtStop, check: check)
                let snap = captureSnapshot ? state.snapshot() : nil
                return Step(words: words, closedSpans: closedSpans, loaded: state.loaded,
                            onGPU: state.onGPU, decoded: state.hasDecoded,
                            samplesUntilPossibleClose: state.samplesUntilPossibleClose, snapshot: snap)
            }
        }
    }

    func close() async {
        _ = try? await InferenceThread.recording.run { [self] in session.withLock { $0 = nil } }
    }
}
