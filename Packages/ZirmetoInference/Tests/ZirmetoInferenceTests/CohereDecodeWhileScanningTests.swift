import AVFoundation
import Foundation
import Synchronization
import Testing
import ZirmetoCore
import ZirmetoEngine
@testable import ZirmetoInference
import ZirmetoNotebook

/// Cohere on the GPU decodes each passage while the rest of the recording is still scanned. The order of the two
/// threads is forced with latches, never with sleeps.
///
/// The recording is 35 s of one tone, all voiced: two passages that the scan closes at the 15 s limit, and a last one
/// that ends with the audio. The scan reads whole seconds, so the first passage is announced after detector frame 500
/// and the second after frame 968.
@Suite struct CohereDecodeWhileScanningTests {
    private static let frameAfterFirstPassage = 501
    private static let frameAfterSecondPassage = 969

    private struct ScanBroke: Error {}
    private struct DecoderBroke: Error {}

    /// Opened once, for every waiter. The time limit only keeps a broken build from hanging.
    private final class Latch: Sendable {
        private let semaphore = DispatchSemaphore(value: 0)

        func open() { semaphore.signal() }

        func wait() {
            guard semaphore.wait(timeout: .now() + 60) == .success else {
                Issue.record("Nothing opened the latch.")
                return
            }
            semaphore.signal()
        }
    }

    private final class Log<Entry: Sendable>: Sendable {
        private let list = Mutex<[Entry]>([])
        var entries: [Entry] { list.withLock { $0 } }
        /// How many entries there are with this one.
        @discardableResult func add(_ entry: Entry) -> Int {
            list.withLock { $0.append(entry); return $0.count }
        }
    }

    /// Lives as long as a scan holds its detector.
    private final class Detector: Sendable {
        private let frames = Mutex(0)
        private let onEnd: @Sendable () -> Void

        init(onEnd: @escaping @Sendable () -> Void) { self.onEnd = onEnd }

        deinit { onEnd() }

        /// The number of this frame, from 1.
        func nextFrame() -> Int { frames.withLock { $0 += 1; return $0 } }
    }

    private final class FakeDecoder: CohereDecoding {
        let selectedBackend: String
        private let run: @Sendable ([Float]) throws -> CohereRecognizedWords

        init(backend: String, run: @escaping @Sendable ([Float]) throws -> CohereRecognizedWords) {
            selectedBackend = backend
            self.run = run
        }

        func decode(_ samples: [Float], language: String?) throws -> CohereRecognizedWords { try run(samples) }
    }

    /// A cache that keeps nothing, as one on a full disk.
    private struct FullCache: CohereRawCaching {
        func get(_ key: CohereRawCacheKey) -> CohereRecognizedWords? { nil }
        func set(_ value: CohereRecognizedWords, for key: CohereRawCacheKey) {}
    }

    /// A cache with room for the first results only, as a run that was stopped leaves it.
    private final class StoppedCache: CohereRawCaching {
        private let kept = CohereRawCache()
        private let room: Mutex<Int>

        init(room: Int) { self.room = Mutex(room) }

        func get(_ key: CohereRawCacheKey) -> CohereRecognizedWords? { kept.get(key) }
        func set(_ value: CohereRecognizedWords, for key: CohereRawCacheKey) {
            let fits = room.withLock { room -> Bool in
                guard room > 0 else { return false }
                room -= 1
                return true
            }
            if fits { kept.set(value, for: key) }
        }
        func cachedIdentities(matchingPrefix prefix: String) -> [String] { kept.cachedIdentities(matchingPrefix: prefix) }
    }

    /// A cache that never keeps the first passage it is given.
    private final class GapCache: CohereRawCaching {
        private let kept = CohereRawCache()
        private let missing = Mutex<CohereRawCacheKey?>(nil)

        func get(_ key: CohereRawCacheKey) -> CohereRecognizedWords? { kept.get(key) }
        func set(_ value: CohereRecognizedWords, for key: CohereRawCacheKey) {
            let refused = missing.withLock { missing -> Bool in
                if missing == nil { missing = key }
                return missing == key
            }
            if !refused { kept.set(value, for: key) }
        }
        func cachedIdentities(matchingPrefix prefix: String) -> [String] { kept.cachedIdentities(matchingPrefix: prefix) }
    }

    private final class Fixture: Sendable {
        /// The thread that decodes.
        static let speechThread = "test speech"

        let root: URL
        let audio: URL
        let verifier: ModelVerifier
        /// The passages given to the GPU's decoder, by their PCM.
        let decoded = Log<String>()
        /// `preferMetal` of every decoder opened.
        let opened = Log<Bool>()
        let events = Log<TranscriptionEvent>()
        private let scans = Mutex(0)
        private let start: [Float]

        /// Whether a scan still holds its detector.
        var scanning: Bool { scans.withLock { $0 > 0 } }

        init(seconds: Int = 35) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-overlap-\(UUID().uuidString)", isDirectory: true)
            audio = root.appendingPathComponent("audio.wav")
            verifier = ModelVerifier { _, _, _ in String(repeating: "0", count: 64) }
            for model in [ModelCatalog.cohereNano, ModelCatalog.vad] {
                try HeadStartPrecomputeTests.installSparseModel(model, in: root)
                verifier.markVerified(model, in: root)
            }
            // The amplitude is this fixture's own, so that its spool file can be told from those of other tests.
            let amplitude = Float.random(in: 0.2..<0.5)
            let step: Double = 2 * Double.pi * 440 / 16_000
            var samples: [Float] = []
            for index in 0..<(seconds * 16_000) {
                let value = Float(sin(step * Double(index)))
                samples.append(amplitude * value)
            }
            start = Array(samples.prefix(4_096))
            let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1,
                                                    interleaved: false))
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
            buffer.frameLength = AVAudioFrameCount(samples.count)
            let channel = try #require(buffer.floatChannelData?.pointee)
            for (index, sample) in samples.enumerated() { channel[index] = sample }
            let file = try AVAudioFile(forWriting: audio, settings: format.settings, commonFormat: .pcmFormatFloat32,
                                       interleaved: false)
            try file.write(from: buffer)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        /// This recording's spool files in the temporary folder.
        func spools() -> Int {
            let expected = start.withUnsafeBytes { Data($0) }
            let folder = FileManager.default.temporaryDirectory
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            return names.filter { name in
                guard name.hasPrefix("cohere-pcm-"),
                      let file = try? FileHandle(forReadingFrom: folder.appendingPathComponent(name)) else { return false }
                defer { try? file.close() }
                return (try? file.read(upToCount: expected.count)) == expected
            }.count
        }

        /// Two words named after the passage's PCM.
        static func words(_ samples: [Float], partial: Bool = false) -> CohereRecognizedWords {
            let tag = String(CohereFinal.pcmSHA256(samples).prefix(8))
            return CohereRecognizedWords(text: "a\(tag) b\(tag)", words: [
                CohereRawWord(text: "a\(tag)", startMs: 100, endMs: 400),
                CohereRawWord(text: "b\(tag)", startMs: 500, endMs: 900),
            ], partial: partial)
        }

        /// `onDecode` gets the number of the decode, from 1; `onFrame` the number of the detector's frame.
        func transcribe(
            gpu: Bool = true, backend: String = "metal", cache: any CohereRawCaching = CohereRawCache(),
            speech: Float = 1, memory: @escaping @Sendable () -> Int64? = { 2 << 30 },
            onOpen: @escaping @Sendable (CohereConfig) throws -> Void = { _ in },
            onFrame: @escaping @Sendable (Int) throws -> Void = { _ in },
            onDecode: @escaping @Sendable (Int, [Float]) throws -> CohereRecognizedWords = { Fixture.words($1) },
            onEvent: @escaping @Sendable (TranscriptionEvent) -> Void = { _ in }
        ) async throws -> TranscriptionResult {
            let runtime = CohereSpeechRuntime(makeDecoder: { config in
                self.opened.add(config.preferMetal)
                try onOpen(config)
                guard config.preferMetal else { return FakeDecoder(backend: "cpu") { Fixture.words($0) } }
                return FakeDecoder(backend: backend) { samples in
                    try onDecode(self.decoded.add(CohereFinal.pcmSHA256(samples)), samples)
                }
            }, makeDetector: { _ in throw JobFailure.model }, usesGPU: { gpu })
            let transcriber = CohereTranscriber(
                models: .init(root: root, verifier: verifier), runtime: runtime, rawCacheFactory: { _ in cache },
                vadFactory: { _ in
                    self.scans.withLock { $0 += 1 }
                    let detector = Detector { self.scans.withLock { $0 -= 1 } }
                    return { _ in
                        try onFrame(detector.nextFrame())
                        return speech
                    }
                },
                languageClassifier: { nil }, availableMemory: memory, physicalCores: { 4 },
                thread: InferenceThread(name: Self.speechThread), nanoTime: { 0 }
            )
            return try await transcriber.transcribe(
                TranscriptionRequest(url: audio, language: "", allowDownload: false)
            ) { event in
                self.events.add(event)
                onEvent(event)
            }
        }
    }

    /// Every segment and word gets a new id in every run.
    private static func withoutIDs(_ result: TranscriptionResult) -> TranscriptionResult {
        let id = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        var result = result
        for segment in result.segments.indices {
            result.segments[segment].id = id
            for word in result.segments[segment].words.indices { result.segments[segment].words[word].id = id }
        }
        return result
    }

    /// The draft after each report of passages, put together as the job does.
    private static func drafts(_ events: [TranscriptionEvent]) -> [[Word]] {
        var passages: [Int: [Word]] = [:]
        var drafts: [[Word]] = []
        for case .passages(let placed) in events {
            for passage in placed { passages[passage.number] = passage.words }
            drafts.append(passages.keys.sorted().flatMap { passages[$0] ?? [] })
        }
        return drafts
    }

    private static func words(_ result: TranscriptionResult) -> [Word] {
        result.segments.flatMap(\.draftWords).map { Word($0.speaker, $0.startMs, $0.endMs, $0.text) }
    }

    @Test func theDraftGrowsDuringTheScanAndAfterItIntoTheResult() async throws {
        for gpu in [true, false] {
            let fixture = try Fixture(), placed = Latch()
            let result = try await fixture.transcribe(gpu: gpu, onFrame: {
                if gpu, $0 == Self.frameAfterSecondPassage { placed.wait() }
            }, onEvent: { event in
                guard case .passages = event else { return }
                // The first passage is there while the scan is held.
                if gpu, Self.drafts(fixture.events.entries).count == 1 { #expect(fixture.scanning) }
                placed.open()
            })
            let events = fixture.events.entries
            let drafts = Self.drafts(events)
            #expect(drafts.map(\.count) == [2, 4, 6])
            #expect(zip(drafts, drafts.dropFirst()).allSatisfy { Array($1.prefix($0.count)) == $0 })
            #expect(drafts.last == Self.words(result))
            // Progress follows every report: it shows the draft.
            for (event, next) in zip(events, events.dropFirst()) {
                guard case .passages = event else { continue }
                guard case .progress = next else {
                    Issue.record("No progress after the passages")
                    continue
                }
            }
        }
    }

    @Test func aPartialPassageIsLeftOutOfTheDraftUntilItIsRecovered() async throws {
        let fixture = try Fixture(), placed = Latch()
        let result = try await fixture.transcribe(onFrame: {
            if $0 == Self.frameAfterSecondPassage { placed.wait() }
        }, onDecode: { number, samples in
            guard number == 1 else { return Fixture.words(samples) }
            return CohereRecognizedWords(text: "again again", words: [
                CohereRawWord(text: "again", startMs: 500, endMs: 100),
            ], partial: true)
        }, onEvent: { event in
            guard case .passages = event else { return }
            placed.open()
        })
        let drafts = Self.drafts(fixture.events.entries), words = Self.words(result)
        #expect(drafts.map(\.count) == [2, 4, 6])
        #expect(drafts.first == Array(words[2..<4]), "the second passage does not wait for the first")
        #expect(drafts.dropFirst().first == Array(words[0..<4]), "the first takes its place before it")
        #expect(drafts.last == words)
        #expect(!drafts.joined().contains { $0.text == "again" })
    }

    @Test func aResumedRunReportsTheCachedPassagesAtOnceWithTheNextOne() async throws {
        let fixture = try Fixture()
        let cache = StoppedCache(room: 2)
        let first = try await fixture.transcribe(cache: cache)
        let earlierEvents = fixture.events.entries.count
        let resumed = try await fixture.transcribe(cache: cache)
        #expect(fixture.decoded.entries.count == 4, "only the third passage is decoded again")
        let drafts = Self.drafts(Array(fixture.events.entries.dropFirst(earlierEvents)))
        #expect(drafts == [Self.words(resumed)])
        #expect(Self.withoutIDs(first) == Self.withoutIDs(resumed))
    }

    /// The live words lack a passage that stays partial: the cached ones after it are not shown one by one.
    @Test func cachedPassagesAfterAPartialOneAreReportedAtOnceWhenTheScanEnds() async throws {
        let fixture = try Fixture()
        let cache = CohereRawCache(), handled = Latch()
        @Sendable func decode(_ number: Int, _ samples: [Float]) -> CohereRecognizedWords {
            number == 1 || number == 4 ? CohereRecognizedWords(text: "again again", words: [], partial: true)
                : Fixture.words(samples)
        }
        _ = try await fixture.transcribe(cache: cache, onDecode: { decode($0, $1) })
        let earlierEvents = fixture.events.entries.count
        let result = try await fixture.transcribe(cache: cache, onFrame: {
            if $0 == Self.frameAfterSecondPassage { handled.wait() }
        }, onDecode: { decode($0, $1) }, onEvent: { event in
            switch event {
            case .passages: #expect(!fixture.scanning)
            // Past the first passage, which ends after 15 s.
            case .progress(let done, _) where done > 20: handled.open()
            default: break
            }
        })
        #expect(fixture.decoded.entries.count == 4, "only the partial passage is decoded again")
        let drafts = Self.drafts(Array(fixture.events.entries.dropFirst(earlierEvents))), words = Self.words(result)
        #expect(words.count == 6)
        #expect(drafts == [Array(words[2..<4]), Array(words[0..<4])], "the recovered passage takes its place")
    }

    @Test func cachedPassagesAfterADecodedOneGoOnGrowingTheDraft() async throws {
        let fixture = try Fixture()
        let cache = GapCache(), shown = Latch()
        _ = try await fixture.transcribe(cache: cache)
        let earlierEvents = fixture.events.entries.count
        let result = try await fixture.transcribe(cache: cache, onFrame: {
            if $0 == Self.frameAfterSecondPassage { shown.wait() }
        }, onEvent: { event in
            guard case .passages = event else { return }
            if Self.drafts(Array(fixture.events.entries.dropFirst(earlierEvents))).count == 2 {
                #expect(fixture.scanning)
                shown.open()
            }
        })
        #expect(fixture.decoded.entries.count == 4, "only the first passage is decoded again")
        let drafts = Self.drafts(Array(fixture.events.entries.dropFirst(earlierEvents))), words = Self.words(result)
        #expect(Array(drafts.prefix(2)) == [Array(words[0..<2]), Array(words[0..<4])])
        #expect(zip(drafts, drafts.dropFirst()).allSatisfy { $0.count <= $1.count })
    }

    @Test func passagesAreDecodedWhileTheScanGoesOnWithTheSameResult() async throws {
        let fixture = try Fixture()
        // The same recording, first one step after the other and then both at once.
        let sequential = try await fixture.transcribe(gpu: false)
        #expect(sequential.segments.flatMap(\.words).count == 6)
        #expect(fixture.decoded.entries.count == 3)
        let earlierEvents = fixture.events.entries.count

        let firstDecode = Latch(), secondPassage = Latch()
        let decoding = Mutex(false)
        let overlapped = try await fixture.transcribe(memory: {
            // A window's own memory is not a shortage for the scan.
            decoding.withLock { $0 } ? 1 : 2 << 30
        }, onFrame: { frame in
            if frame == Self.frameAfterFirstPassage { firstDecode.wait() }
            if frame == Self.frameAfterSecondPassage { secondPassage.open() }
        }, onDecode: { number, samples in
            if number == 4 {
                #expect(fixture.scanning)
                #expect(fixture.spools() == 1)
                decoding.withLock { $0 = true }
                firstDecode.open()
                secondPassage.wait()
                decoding.withLock { $0 = false }
            }
            return Fixture.words(samples)
        })
        #expect(Self.withoutIDs(sequential) == Self.withoutIDs(overlapped))
        let passages = fixture.decoded.entries
        #expect(passages.count == 6)
        #expect(Set(passages).count == 3)
        #expect(Array(passages.prefix(3)) == Array(passages.suffix(3)))
        #expect(fixture.opened.entries == [true, true], "once in each run")
        #expect(!fixture.scanning)
        #expect(fixture.spools() == 0)

        let progress = fixture.events.entries.dropFirst(earlierEvents).compactMap { event -> (done: Double, total: Double)? in
            if case .progress(let done, let total) = event { (done, total) } else { nil }
        }
        #expect(progress.first?.done == 0)
        #expect(progress.allSatisfy { $0.total == 35 })
        #expect(zip(progress, progress.dropFirst()).allSatisfy { $0.done <= $1.done })
        #expect(progress.last?.done == 35)
    }

    @Test func aCacheThatKeepsNothingDoesNotCostASecondDecode() async throws {
        let fixture = try Fixture()
        let decoded = Latch()
        let result = try await fixture.transcribe(cache: FullCache(), onFrame: {
            if $0 == Self.frameAfterFirstPassage { decoded.wait() }
        }, onDecode: { _, samples in
            decoded.open()
            return Fixture.words(samples)
        })
        #expect(result.segments.flatMap(\.words).count == 6)
        #expect(fixture.decoded.entries.count == 3)
        #expect(Set(fixture.decoded.entries).count == 3)
    }

    @Test func aCancelEndsBothAndRemovesTheSpool() async throws {
        let fixture = try Fixture()
        let started = LiveTranscriptionGuardTests.EventGate(), cancelled = Latch()
        let task = Task {
            // A run that fails before its first decode must not leave the test waiting.
            defer { started.signal() }
            return try await fixture.transcribe(onFrame: {
                if $0 == Self.frameAfterFirstPassage { cancelled.wait() }
            }, onDecode: { _, samples in
                started.signal()
                cancelled.wait()
                return Fixture.words(samples)
            })
        }
        await started.wait()
        #expect(fixture.scanning)
        #expect(fixture.spools() == 1)
        task.cancel()
        cancelled.open()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(!fixture.scanning)
        #expect(fixture.spools() == 0)
        #expect(fixture.decoded.entries.count == 1)
    }

    @Test func aScanThatFailsDuringADecodeGivesItsOwnError() async throws {
        let fixture = try Fixture()
        let decoding = Latch(), failing = Latch()
        await #expect(throws: ScanBroke.self) {
            _ = try await fixture.transcribe(onFrame: {
                guard $0 == Self.frameAfterFirstPassage else { return }
                decoding.wait()
                failing.open()
                throw ScanBroke()
            }, onDecode: { _, samples in
                decoding.open()
                failing.wait()
                return Fixture.words(samples)
            })
        }
        #expect(!fixture.scanning)
        #expect(fixture.spools() == 0)
        #expect(fixture.decoded.entries.count == 1)
    }

    @Test func aDecoderThatKeepsFailingGivesTheSameFailureAsAfterTheScan() async throws {
        // Beside the scan a failure is only met early: the passage is tried again after it.
        for gpu in [true, false] {
            let untimed = try Fixture(), decoding = Latch()
            await #expect(throws: JobFailure.timings) {
                _ = try await untimed.transcribe(gpu: gpu, onFrame: {
                    if gpu, $0 == Self.frameAfterFirstPassage { decoding.wait() }
                }, onDecode: { number, _ in
                    #expect(untimed.scanning == (gpu && number == 1))
                    decoding.open()
                    return CohereRecognizedWords(text: "no times", words: [])
                })
            }
            #expect(untimed.decoded.entries.count == (gpu ? 2 : 1))
            #expect(Set(untimed.decoded.entries).count == 1)
            #expect(!untimed.scanning)
            #expect(untimed.spools() == 0)

            let unopened = try Fixture(), opening = Latch()
            await #expect(throws: JobFailure.model) {
                _ = try await unopened.transcribe(gpu: gpu, onOpen: { _ in
                    #expect(unopened.scanning == (gpu && unopened.opened.entries.count == 1))
                    opening.open()
                    throw DecoderBroke()
                }, onFrame: {
                    if gpu, $0 == Self.frameAfterFirstPassage { opening.wait() }
                })
            }
            #expect(unopened.opened.entries.count == (gpu ? 2 : 1))
            #expect(!unopened.scanning)
            #expect(unopened.spools() == 0)
        }
    }

    /// The GPU is refused to an app in the background, which may be back before the scan ends.
    @Test func aDecoderThatFailsOnlyDuringTheScanDoesNotFailTheJob() async throws {
        for failing in [1, 2] {
            let fixture = try Fixture(), failed = Latch()
            let held = failing == 1 ? Self.frameAfterFirstPassage : Self.frameAfterSecondPassage
            let result = try await fixture.transcribe(onOpen: { _ in
                #expect(fixture.scanning == (fixture.opened.entries.count == 1))
            }, onFrame: {
                if $0 == held { failed.wait() }
            }, onDecode: { number, samples in
                #expect(fixture.scanning == (number <= failing))
                if number == failing {
                    failed.open()
                    throw DecoderBroke()
                }
                return Fixture.words(samples)
            })
            #expect(result.segments.flatMap(\.words).count == 6)
            #expect(fixture.decoded.entries.count == 4, "only the failed passage is decoded twice")
            #expect(Set(fixture.decoded.entries).count == 3)
            #expect(fixture.opened.entries == [true, true], "a new session after the failure")
            let drafts = Self.drafts(fixture.events.entries)
            #expect(drafts.map(\.count) == [2, 4, 6], "nothing is lost or said twice")
            #expect(drafts.last == Self.words(result))
        }

        let fixture = try Fixture(), refused = Latch()
        let result = try await fixture.transcribe(onOpen: { _ in
            guard fixture.opened.entries.count == 1 else { return }
            refused.open()
            throw DecoderBroke()
        }, onFrame: {
            if $0 == Self.frameAfterFirstPassage { refused.wait() }
        })
        #expect(result.segments.flatMap(\.words).count == 6)
        #expect(fixture.decoded.entries.count == 3)
        #expect(fixture.opened.entries == [true, true])
    }

    @Test func aScanThatFailsAfterTheDecoderStillGivesItsOwnError() async throws {
        let fixture = try Fixture(), decoding = Latch()
        await #expect(throws: ScanBroke.self) {
            _ = try await fixture.transcribe(onFrame: {
                if $0 == Self.frameAfterFirstPassage { decoding.wait() }
                if $0 == Self.frameAfterSecondPassage { throw ScanBroke() }
            }, onDecode: { _, _ in
                decoding.open()
                return CohereRecognizedWords(text: "no times", words: [])
            })
        }
        #expect(!fixture.scanning)
        #expect(fixture.spools() == 0)
        #expect(fixture.decoded.entries.count == 1)
    }

    @Test func anEarlierPassagesFailureComesBeforeALaterOnes() async throws {
        let fixture = try Fixture()
        let first = Latch(), second = Latch()
        await #expect(throws: JobFailure.timings) {
            _ = try await fixture.transcribe(memory: {
                // Beside the model of the final pass there is no room for the one that recovers a passage.
                fixture.opened.entries.count == 2 ? CohereMemory.beforeWindowBytes : 2 << 30
            }, onFrame: {
                if $0 == Self.frameAfterFirstPassage { first.wait() }
                if $0 == Self.frameAfterSecondPassage { second.wait() }
            }, onDecode: { number, _ in
                if number == 1 {
                    first.open()
                    return CohereRecognizedWords(text: "again again", words: [], partial: true)
                }
                second.open()
                throw DecoderBroke()
            })
        }
        #expect(fixture.decoded.entries.count == 2)
        #expect(fixture.opened.entries == [true, true])
    }

    @Test func aPartialPassageIsDecodedOnceAndRecoveredAfterTheScan() async throws {
        let fixture = try Fixture()
        let cache = CohereRawCache(), decoding = Latch()
        let result = try await fixture.transcribe(cache: cache, onOpen: { config in
            if !config.preferMetal { #expect(!fixture.scanning) }
        }, onFrame: {
            if $0 == Self.frameAfterFirstPassage { decoding.wait() }
        }, onDecode: { number, samples in
            decoding.open()
            return number == 1 ? CohereRecognizedWords(text: "again again", words: [], partial: true) : Fixture.words(samples)
        })
        #expect(result.segments.flatMap(\.words).count == 6)
        #expect(fixture.decoded.entries.count == 3)
        #expect(fixture.opened.entries == [true, false], "the processor recovers the passage")

        // Only the two complete passages are in the cache: the first is decoded again by the next run.
        _ = try await fixture.transcribe(cache: cache)
        #expect(fixture.decoded.entries.count == 4)
        #expect(fixture.decoded.entries.last == fixture.decoded.entries.first)
    }

    @Test func theProcessorDecodesOnlyAfterTheScan() async throws {
        // A device without a usable GPU, and a model that the GPU refused.
        for gpu in [false, true] {
            let fixture = try Fixture()
            let result = try await fixture.transcribe(gpu: gpu, backend: "cpu", onDecode: { _, samples in
                #expect(!fixture.scanning)
                #expect(fixture.events.entries.contains(.decodingOnProcessor))
                return Fixture.words(samples)
            })
            #expect(result.segments.flatMap(\.words).count == 6)
            #expect(fixture.decoded.entries.count == 3)
            #expect(fixture.opened.entries.count == 1)
            #expect(fixture.events.entries.filter { $0 == .decodingOnProcessor }.count == 1)
        }
    }

    @Test func aSilentRecordingNeverOpensTheDecoder() async throws {
        let fixture = try Fixture(seconds: 20)
        let result = try await fixture.transcribe(speech: 0)
        #expect(result.segments.isEmpty)
        #expect(fixture.opened.entries.isEmpty)
        #expect(fixture.events.entries.last == .progress(done: 20, total: 20))
    }

    @Test func cachedPassagesDoNotOpenTheDecoder() async throws {
        let fixture = try Fixture()
        let cache = CohereRawCache()
        let first = try await fixture.transcribe(cache: cache)
        #expect(fixture.opened.entries.count == 1)
        // The second scan goes on only once a cached passage has been handled beside it.
        let handled = Latch()
        let second = try await fixture.transcribe(cache: cache, onFrame: {
            if $0 == Self.frameAfterSecondPassage { handled.wait() }
        }, onEvent: {
            if case .progress(let done, _) = $0, done > 0 { handled.open() }
        })
        #expect(Self.withoutIDs(first) == Self.withoutIDs(second))
        #expect(Self.drafts(fixture.events.entries).count == 3, "the second run has its result at once")
        #expect(fixture.opened.entries.count == 1)
        #expect(fixture.decoded.entries.count == 3)
    }

    @Test func tooLittleMemoryForTheModelFailsWithoutOpeningIt() async throws {
        let fixture = try Fixture()
        let short = Mutex(false)
        await #expect(throws: JobFailure.memory) {
            _ = try await fixture.transcribe(memory: {
                short.withLock { $0 } ? CohereMemory.beforeLoadBytes - 1 : 2 << 30
            }, onFrame: {
                // Before the end of the block that closes the first passage.
                if $0 == Self.frameAfterFirstPassage - 1 { short.withLock { $0 = true } }
            })
        }
        #expect(fixture.opened.entries.isEmpty)
        #expect(fixture.spools() == 0)
    }

    /// Only the speech thread finds too little memory, once: before it loads the model, or with the model loaded.
    @Test func aShortDipInMemoryOnlyPutsTheWordsOffUntilTheScanIsOver() async throws {
        for loaded in [false, true] {
            let fixture = try Fixture(), asked = Latch()
            let dip = Mutex(false)
            let result = try await fixture.transcribe(memory: {
                guard Thread.current.name == Fixture.speechThread, dip.withLock({ $0 }) else { return 2 << 30 }
                dip.withLock { $0 = false }
                asked.open()
                return 1
            }, onOpen: { _ in
                #expect(fixture.scanning == loaded)
                if loaded { dip.withLock { $0 = true } }
            }, onFrame: {
                // Before the end of the block that closes the first passage.
                if !loaded, $0 == Self.frameAfterFirstPassage - 1 { dip.withLock { $0 = true } }
                if $0 == Self.frameAfterFirstPassage { asked.wait() }
            }, onDecode: { _, samples in
                #expect(!fixture.scanning)
                return Fixture.words(samples)
            })
            #expect(result.segments.flatMap(\.words).count == 6)
            #expect(fixture.decoded.entries.count == 3)
            #expect(fixture.opened.entries == [true])
        }
    }

    /// Bug class 1: a long recording can close thousands of passages before the first one is decoded. Eight times as
    /// many take about eight times as long.
    @Test func aLongBacklogIsTakenInOrderInLinearTime() throws {
        func take(_ count: Int) throws -> Duration {
            let closed = Latch(), taken = Latch()
            var next = 0, inOrder = true
            let elapsed = try measureThreadCPU {
                try ScanThread.run(scan: { onSpan in
                    for index in 0..<count { onSpan(.init(startSample: index, endSample: index + 1), 1) }
                    closed.open()
                    taken.wait()
                }, decode: { span, _ in
                    if next == 0 { closed.wait() }
                    inOrder = inOrder && span.startSample == next
                    next += 1
                    if next == count { taken.open() }
                    return true
                })
            }.elapsed
            #expect(next == count)
            #expect(inOrder)
            return elapsed
        }
        var small = Duration.seconds(60), large = Duration.seconds(60)
        for _ in 0..<3 {
            small = min(small, try take(10_000))
            large = min(large, try take(80_000))
        }
        #expect(large < small * 24, "\(small) for 10,000 passages, \(large) for 80,000")
    }
}
