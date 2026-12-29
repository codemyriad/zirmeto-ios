import AVFoundation
import ZirmetoCore
import Foundation
import Synchronization
import Testing
import ZirmetoEngine
import ZirmetoEngineTesting
import ZirmetoNotebook
@testable import ZirmetoInference

/// `SpeakerAnalyzer` over a fake native runtime: the whole-file analysis of a speakers-only job or an Apple Speech
/// transcription (streaming Sortformer in 27.19 s windows, then CAM++ from the clips), the engines a Parakeet
/// run streams with, and the models' status. The model files are sparse files of the pinned sizes in their revision
/// directories; the per-session check passes unless a test says otherwise.
@Suite(.serialized) struct SpeakerAnalyzerTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private var root: URL { folder.appendingPathComponent("models", isDirectory: true) }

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

    /// A verifier that has checked every model already, as after an install in this session.
    private func checked() -> ModelVerifier {
        let verifier = ModelVerifier { _, _, _ in "" }
        for model in ModelCatalog.all { verifier.markVerified(model, in: root) }
        return verifier
    }

    /// One more turn is available at the end of the file than was used to collect voice clips.
    private final class WithReply: StreamingDiarizer {
        let base: any StreamingDiarizer
        init(_ base: any StreamingDiarizer) { self.base = base }
        var turns: [DiarizerTurn] {
            (base.turns + [DiarizerTurn(10_000, 10_250, 1)]).sorted { $0.startMs < $1.startMs }
        }
        var elapsedMs: Int64 { base.elapsedMs }
        var state: DiarizerState { base.state }
        func process(_ audio: PcmAudio, startMs: Int64) throws -> [DiarizerTurn] {
            try base.process(audio, startMs: startMs)
        }
    }

    private func analyzer(_ engines: FakeSpeakerEngines, linked: Bool = true,
                          verifier: ModelVerifier? = nil, fileThreads: @escaping @Sendable () async -> Int32 = { 2 },
                          withReply: Bool = false, memory: Int64? = nil,
                          opened: @escaping @Sendable (Int32, Diarization.TurnPolicy) -> Void = { _, _ in }) -> SpeakerAnalyzer {
        let repository = ModelRepository(root: root, consent: Consent(), fetcher: Unused(), verifier: verifier ?? checked())
        let installer = PinnedModelInstaller(models: repository, storage: Unlimited(), online: { true })
        let runtime = SpeakerRuntime(linked: linked, makeDiarizer: { _, restored, threads, policy in
            opened(threads, policy)
            let base = try engines.openDiarizer(restored: restored)
            if withReply { return WithReply(base) }
            return base
        }, prints: { _, audio, windows, active in try engines.prints(audio, windows: windows, active: active) })
        return SpeakerAnalyzer(models: SpeakerModels(repository: repository, installer: installer), runtime: runtime,
                               availableMemory: { memory }, thread: .speech, fileThreads: fileThreads)
    }

    private func install(_ model: ModelDescriptor) throws {
        let directory = model.directory(in: root)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for artifact in model.artifacts {
            let url = directory.appendingPathComponent(artifact.name)
            FileManager.default.createFile(atPath: url.path, contents: nil)
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(artifact.size))
            try handle.close()
        }
        try Data("notices".utf8).write(to: directory.appendingPathComponent(ModelDescriptor.noticeFile))
    }

    /// `seconds` of quiet 16 kHz audio.
    private func audio(seconds: Int) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("audio.wav")
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(seconds * 16_000)))
        buffer.frameLength = buffer.frameCapacity
        for index in 0..<Int(buffer.frameLength) { buffer.floatChannelData![0][index] = 0.01 }
        try file.write(from: buffer)
        return url
    }

    /// A until 35 s, B after it, on the window's clock.
    private static let twoSpeakers: FakeSpeakerEngines.Turns = { startMs, durationMs in
        let change = 35_000 - startMs
        return [DiarizerTurn(0, min(max(change, 0), durationMs), 0), DiarizerTurn(max(change, 0), durationMs, 1)]
            .filter { $0.endMs > $0.startMs }
    }

    private let words = (0..<70).map { Word("old", Int64($0) * 1000, Int64($0) * 1000 + 800, "w\($0)") }

    @Test func moreWorkersRequireExternalPowerAndThermalHeadroom() {
        func count(charging: Bool = true, lowPower: Bool = false,
                   thermal: ProcessInfo.ThermalState = .nominal, processors: Int = 6) -> Int32 {
            SpeakerAnalyzer.finalThreads(charging: charging, lowPower: lowPower,
                                         thermal: thermal, activeProcessors: processors)
        }
        #expect(count() == 4)
        #expect(count(thermal: .fair, processors: 4) == 4)
        #expect(count(charging: false) == 2)
        #expect(count(lowPower: true) == 2)
        #expect(count(thermal: .serious) == 2)
        #expect(count(thermal: .critical) == 2)
        #expect(count(processors: 3) == 2)
    }

    @Test func chargingIsRecheckedForEachFileAndDoesNotAffectRecording() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try install(ModelCatalog.diarization)
        let url = try audio(seconds: 30)
        let selected = Mutex<Int32>(4)
        let opened = Mutex<[Int32]>([])
        let policies = Mutex<[Diarization.TurnPolicy]>([])
        let speakers = analyzer(FakeSpeakerEngines(turns: Self.twoSpeakers), fileThreads: { selected.withLock { $0 } },
                                opened: { count, policy in
                                    opened.withLock { $0.append(count) }
                                    policies.withLock { $0.append(policy) }
                                })
        let streaming = try #require(await speakers.streamingEngines())
        _ = try streaming.openDiarizer(restored: nil)
        for threads: Int32 in [4, 2] {
            selected.withLock { $0 = threads }
            let result = try await speakers.analyze(url: url, words: words, allowDownload: false) { _ in }
            #expect(result.diarizerThreads == threads)
            let record = TranscriptProvenance.SpeakerDiarization.sortformer(
                revision: "r", sha256: "s", elapsedMs: 1, turnCount: 2, speakerCount: 1,
                streaming: result.streaming, threads: result.diarizerThreads, turnPolicy: result.turnPolicy)
            #expect(result.transcript == nil)
            #expect(result.streaming)
            #expect(record.minDurationOn == 0.15)
            #expect(record.incremental?.contains("longer than 0.3 s") == true)
            #expect(record.backend.hasSuffix("CPU, \(threads) threads"))
        }
        #expect(opened.withLock { $0 } == [2, 4, 2])
        #expect(policies.withLock { $0 } == [.standard, .shortReplies, .shortReplies])
    }

    @Test func theWholeFileIsReadInWindowsOfOneModelCallAndEachSpeakerGetsAPrint() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try install(ModelCatalog.diarization)
        try install(ModelCatalog.voiceprint)
        let windows = Mutex<[[Int64]]>([])
        let engines = FakeSpeakerEngines { startMs, durationMs in
            windows.withLock { $0.append([startMs, durationMs]) }
            return Self.twoSpeakers(startMs, durationMs)
        }
        let speakers = analyzer(engines)
        #expect(await speakers.modelStatus() == .ready)
        let fractions = Mutex<[Double]>([])
        let analysis = try await speakers.analyze(url: try audio(seconds: 70), words: words, allowDownload: false) { event in
            if case .analyzing(let fraction) = event { fractions.withLock { $0.append(fraction) } }
        }
        #expect(windows.withLock { $0 } == [[0, 27_190], [25_190, 27_190], [50_380, 19_620]])
        // The turns on the recording clock, with ids of the analysis's own.
        #expect(engines.opened == [nil])
        let prefix = try #require(Self.runPrefix(analysis))
        #expect(analysis.turns.map(\.speakerID).uniqued() == [prefix + "1", prefix + "2"])
        #expect(analysis.turns.first?.start == 0 && analysis.turns.last?.end == 70)
        #expect(analysis.transcript == nil, "the note attributes its own words")
        #expect(analysis.streaming && analysis.printsReady)
        #expect(analysis.prints.map(\.speakerID) == [prefix + "1", prefix + "2"], "each print under its speaker's id")
        #expect(analysis.prints.allSatisfy { $0.model == VoiceprintModel.sha256 && $0.vector.count == 512 })
        // The clips are the selection's: at most 45 s each, the words told apart by the window's turns.
        let requested = try #require(engines.printRequests.first)
        #expect(requested.values.allSatisfy { $0.reduce(0) { $0 + $1.endSample - $1.startSample } <= 45 * 16_000 })
        #expect(fractions.withLock { $0 }.last == 1)
        #expect(fractions.withLock { $0 } == fractions.withLock { $0 }.sorted())
    }

    @Test func aReplyChangesTheWordsSpeakerWithoutChangingTheVoiceClips() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try install(ModelCatalog.diarization)
        try install(ModelCatalog.voiceprint)
        let url = try audio(seconds: 25)
        let engines = FakeSpeakerEngines { _, _ in
            [DiarizerTurn(0, 10_000, 0), DiarizerTurn(11_000, 15_000, 0), DiarizerTurn(15_000, 25_000, 1)]
        }
        let reply = [TranscriptSegment(text: "Yes", start: 10, end: 10.25,
                                       words: [TimedWord(text: "Yes", start: 10, end: 10.25)])]
        for extra in [false, true] {
            let analysis = try await analyzer(engines, withReply: extra).analyze(
                url: url, words: Array(words.prefix(25)), allowDownload: false, progress: { _ in })
            let prefix = try #require(Self.runPrefix(analysis))
            #expect(analysis.transcript == nil)
            let assigned = SpeakerAttribution.assign(reply, turns: analysis.turns)
            #expect(assigned.first?.speakerID == prefix + (extra ? "2" : "1"))
        }
        let requests = engines.printRequests.map { request in
            request.sorted { $0.key < $1.key }.map { $0.value }
        }
        try #require(requests.count == 2 && requests[0].count == 2)
        #expect(requests[0] == requests[1])
    }

    /// D56 and D59 as amended: every analysis writes speaker ids of its own, so Identify speakers run again never
    /// gives its speakers an earlier run's ids, and with them that run's names or saved voices.
    @Test func everyAnalysisHasSpeakerIdsOfItsOwn() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try install(ModelCatalog.diarization)
        try install(ModelCatalog.voiceprint)
        let speakers = analyzer(FakeSpeakerEngines(turns: Self.twoSpeakers))
        let url = try audio(seconds: 70)
        let first = try await speakers.analyze(url: url, words: words, allowDownload: false) { _ in }
        let second = try await speakers.analyze(url: url, words: words, allowDownload: false) { _ in }
        let firstPrefix = try #require(Self.runPrefix(first)), secondPrefix = try #require(Self.runPrefix(second))
        #expect(firstPrefix != secondPrefix)
        let firstIDs = Set(first.turns.map(\.speakerID) + first.prints.map(\.speakerID))
        let secondIDs = Set(second.turns.map(\.speakerID) + second.prints.map(\.speakerID))
        #expect(firstIDs.count == 2 && secondIDs.count == 2)
        #expect(firstIDs.isDisjoint(with: secondIDs), "the same voices, told apart again, under new ids")
    }

    /// The diarizer beside the words and the rest after them find what the whole-file analysis finds, with the same
    /// windows and turn policy, with a worker less, and the diarizer runs once, off the thread that decodes the words.
    @Test func listeningBeforeTheWordsAreKnownFindsTheSameSpeakers() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try install(ModelCatalog.diarization)
        try install(ModelCatalog.voiceprint)
        let url = try audio(seconds: 70)
        let windows = Mutex<[[Int64]]>([]), threads = Mutex<[String?]>([]), opened = Mutex<[String]>([])
        let engines = FakeSpeakerEngines { startMs, durationMs in
            windows.withLock { $0.append([startMs, durationMs]) }
            threads.withLock { $0.append(Thread.current.name) }
            return Self.twoSpeakers(startMs, durationMs)
        }
        // The turns at the end of the file hold one more than the windows gave.
        let speakers = analyzer(engines, fileThreads: { 4 }, withReply: true) { count, policy in
            opened.withLock { $0.append("\(count) \(policy)") }
        }
        let whole = try await speakers.analyze(url: url, words: words, allowDownload: false) { _ in }
        let fractions = Mutex<[Double]>([])
        let heard = try #require(try await speakers.listen(url: url, mayRun: { true }, progress: { fraction in
            fractions.withLock { $0.append(fraction) }
        }))
        let split = try await speakers.analyze(url: url, words: words, heard: heard)

        #expect(windows.withLock { $0 } == [[0, 27_190], [25_190, 27_190], [50_380, 19_620], [0, 27_190], [25_190, 27_190],
                                            [50_380, 19_620]])
        let expectedThreads: [String?] = Array(repeating: "Zirmeto speech", count: 3)
            + Array(repeating: "Zirmeto speakers", count: 3)
        #expect(threads.withLock { $0 } == expectedThreads)
        let opens = opened.withLock { $0 }
        #expect(opens == ["4 \(whole.turnPolicy)", "3 \(whole.turnPolicy)"], "the same turn policy")
        #expect(fractions.withLock { $0 }.count == 3 && fractions.withLock { $0 }.last == 1)

        let wholePrefix = try #require(Self.runPrefix(whole)), splitPrefix = try #require(Self.runPrefix(split))
        #expect(wholePrefix != splitPrefix)
        func turns(_ analysis: SpeakerAnalysis, _ prefix: String) -> [SpeakerTurn] {
            analysis.turns.map { SpeakerTurn(speakerID: String($0.speakerID.dropFirst(prefix.count)), start: $0.start, end: $0.end) }
        }
        #expect(turns(split, splitPrefix) == turns(whole, wholePrefix))
        #expect(split.turns.count == heard.turns.count)
        #expect(split.prints.map(\.speechSeconds) == whole.prints.map(\.speechSeconds))
        #expect(split.prints.count == 2 && split.printsReady)
        let clips = engines.printRequests.map { request in request.sorted { $0.key < $1.key }.map(\.value) }
        try #require(clips.count == 2)
        #expect(clips[0] == clips[1], "the voice clips are picked with the words")
        #expect(split.elapsedMs == whole.elapsedMs)
        #expect(whole.diarizerThreads == 4 && split.diarizerThreads == 3 && split.turnPolicy == whole.turnPolicy)
        #expect(split.streaming && split.transcript == nil)
    }

    @Test func withoutTheVoiceprintModelTheHeardTurnsAreTheAnalysis() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try install(ModelCatalog.diarization)
        let url = try audio(seconds: 30)
        let speakers = analyzer(FakeSpeakerEngines(turns: Self.twoSpeakers))
        let heard = try #require(try await speakers.listen(url: url, mayRun: { true }, progress: { _ in }))
        let analysis = try await speakers.analyze(url: url, words: words, heard: heard)
        let prefix = try #require(Self.runPrefix(analysis))
        #expect(analysis.turns == heard.turns.map { $0.speakerTurn(prefix: prefix) })
        #expect(analysis.prints.isEmpty && !analysis.printsReady)
    }

    @Test func listeningWaitsBetweenWindowsWhileItMayNotRunAndACancelEndsTheWait() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try install(ModelCatalog.diarization)
        let url = try audio(seconds: 70)
        let windows = Mutex(0), refused = Mutex(0)
        let engines = FakeSpeakerEngines { startMs, durationMs in
            windows.withLock { $0 += 1 }
            return Self.twoSpeakers(startMs, durationMs)
        }
        let speakers = analyzer(engines)
        let listening = Task {
            try await speakers.listen(url: url, mayRun: {
                if windows.withLock({ $0 }) == 0 { return true }
                refused.withLock { $0 += 1 }
                return false
            }, progress: { _ in })
        }
        let deadline = ContinuousClock.now + .seconds(30)
        while refused.withLock({ $0 }) < 3, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(refused.withLock { $0 } >= 3)
        listening.cancel()
        await #expect(throws: CancellationError.self) { try await listening.value }
        #expect(windows.withLock { $0 } == 1)
    }

    @Test func listeningNeedsTheDiarizersMemoryAndTheRestDoesNot() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try install(ModelCatalog.diarization)
        try install(ModelCatalog.voiceprint)
        let url = try audio(seconds: 30)
        let engines = FakeSpeakerEngines(turns: Self.twoSpeakers)
        let heard = try #require(try await analyzer(engines).listen(url: url, mayRun: { true }, progress: { _ in }))
        let short = analyzer(engines, memory: SpeakerMemory.beforeDiarizerBytes - 1)
        await #expect(throws: JobFailure.memory) {
            try await short.listen(url: url, mayRun: { true }, progress: { _ in })
        }
        #expect(engines.opened.count == 1)
        #expect(try await short.analyze(url: url, words: words, heard: heard).prints.isEmpty == false)
    }

    /// The prefix of an analysis's speaker ids, `<UUID>_` as `WindowSpeakers.freshPrefix()` makes it, when every
    /// turn and print shares it.
    static func runPrefix(_ analysis: SpeakerAnalysis) -> String? {
        let ids = analysis.turns.map(\.speakerID) + analysis.prints.map(\.speakerID)
        guard let first = ids.first, let cut = first.lastIndex(of: "_") else { return nil }
        let prefix = String(first[...cut])
        guard UUID(uuidString: String(prefix.dropLast())) != nil, ids.allSatisfy({ $0.hasPrefix(prefix) }) else { return nil }
        return prefix
    }

    @Test func withoutTheVoiceprintModelTheSpeakersAreToldApartWithoutPrints() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try install(ModelCatalog.diarization)
        let engines = FakeSpeakerEngines(turns: Self.twoSpeakers)
        let speakers = analyzer(engines)
        #expect(await speakers.modelStatus() == .notDownloaded, "the row needs both")
        #expect(await speakers.streamingEngines() != nil, "a Parakeet run still tells speakers apart")
        #expect(await speakers.printsReady() == false)
        let analysis = try await speakers.analyze(url: try audio(seconds: 30), words: words, allowDownload: false) { _ in }
        #expect(analysis.turns.map(\.speakerID).uniqued() == [try #require(Self.runPrefix(analysis)) + "1"])
        #expect(analysis.prints.isEmpty && !analysis.printsReady)
        #expect(engines.printRequests.isEmpty)
        // Without the diarizer nothing can be told apart, and nothing is fetched without consent.
        try FileManager.default.removeItem(at: ModelCatalog.diarization.directory(in: root))
        await #expect(throws: SpeakerAnalysisError.needsConsent) {
            try await speakers.analyze(url: try audio(seconds: 30), words: words, allowDownload: false) { _ in }
        }
    }

    /// D16 §4 for the speaker models: hashed once a session, on the speech thread (never on the cooperative pool). A
    /// diarizer that fails its check is removed: the streaming run gets no engines (every word one voice, and the next
    /// run downloads it again), and a whole-file analysis fails with File check failed, whose Download again installs
    /// it. A CAM++ that fails is removed and the speakers are still told apart.
    @Test func aDiarizerThatFailsItsCheckGivesNoEngines() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try install(ModelCatalog.diarization)
        try install(ModelCatalog.voiceprint)
        let threads = Mutex<Set<String>>([])
        let bad = ModelVerifier { _, _, _ in
            threads.withLock { _ = $0.insert(Thread.current.name ?? "") }
            return "not the pin"
        }
        let speakers = analyzer(FakeSpeakerEngines(turns: Self.twoSpeakers), verifier: bad)
        #expect(await speakers.streamingEngines() == nil)
        #expect(threads.withLock { $0 } == ["Zirmeto speech"])
        #expect(!ModelCatalog.diarization.ready(in: root))
        #expect(!FileManager.default.fileExists(atPath: ModelCatalog.diarization.directory(in: root).path),
                "the revision is removed")
        #expect(ModelCatalog.voiceprint.ready(in: root), "CAM++ is checked only with a diarizer that passed")

        try install(ModelCatalog.diarization)
        await #expect(throws: SpeakerAnalysisError.download(.fileCheckFailed, requiredFreeBytes: 0)) {
            try await speakers.analyze(url: try audio(seconds: 30), words: words, allowDownload: false) { _ in }
        }
        #expect(!ModelCatalog.diarization.ready(in: root))
    }

    @Test func aVoiceprintModelThatFailsItsCheckIsRemovedAndTheSpeakersAreStillToldApart() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try install(ModelCatalog.diarization)
        try install(ModelCatalog.voiceprint)
        let pins = Dictionary(uniqueKeysWithValues: ModelCatalog.all.flatMap(\.artifacts).map { ($0.name, $0.sha256) })
        let hashed = Mutex(0)
        let verifier = ModelVerifier { file, _, _ in
            hashed.withLock { $0 += 1 }
            return file.lastPathComponent == ModelCatalog.voiceprintModel.name ? "" : pins[file.lastPathComponent] ?? ""
        }
        let speakers = analyzer(FakeSpeakerEngines(turns: Self.twoSpeakers), verifier: verifier)
        #expect(await speakers.streamingEngines() != nil)
        #expect(await speakers.printsReady() == false)
        #expect(!ModelCatalog.voiceprint.ready(in: root))
        #expect(hashed.withLock { $0 } == 2)
        // Checked once a session: the next run hashes nothing.
        #expect(await speakers.streamingEngines() != nil)
        #expect(hashed.withLock { $0 } == 2)
    }

    /// A file that cannot be read (EIO, EACCES) is never loaded unchecked and retires nothing: a diarizer gives no
    /// engines and fails the analysis with MODEL, not File check failed, whose Download again could not help (the
    /// files are still installed).
    @Test func aDiarizerThatCannotBeReadFailsWithModelAndStaysInstalled() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try install(ModelCatalog.diarization)
        try install(ModelCatalog.voiceprint)
        let unreadable = ModelVerifier { _, _, _ in throw POSIXError(.EIO) }
        let engines = FakeSpeakerEngines(turns: Self.twoSpeakers)
        let speakers = analyzer(engines, verifier: unreadable)
        #expect(await speakers.streamingEngines() == nil)
        await #expect(throws: JobFailure.model) {
            try await speakers.analyze(url: try audio(seconds: 30), words: words, allowDownload: true) { _ in }
        }
        #expect(engines.opened.isEmpty, "nothing loads")
        #expect(ModelCatalog.diarization.ready(in: root) && ModelCatalog.voiceprint.ready(in: root))
    }

    /// A CAM++ that cannot be read is left out until a check reads it: the speakers are told apart and nobody is named,
    /// and nothing is removed.
    @Test func aVoiceprintModelThatCannotBeReadIsLeftOutAndKept() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try install(ModelCatalog.diarization)
        try install(ModelCatalog.voiceprint)
        let pins = Dictionary(uniqueKeysWithValues: ModelCatalog.all.flatMap(\.artifacts).map { ($0.name, $0.sha256) })
        let unreadable = Mutex(true)
        let verifier = ModelVerifier { file, _, _ in
            if file.lastPathComponent == ModelCatalog.voiceprintModel.name, unreadable.withLock({ $0 }) {
                throw POSIXError(.EACCES)
            }
            return pins[file.lastPathComponent] ?? ""
        }
        let engines = FakeSpeakerEngines(turns: Self.twoSpeakers)
        let speakers = analyzer(engines, verifier: verifier)
        #expect(await speakers.streamingEngines() != nil)
        #expect(await speakers.printsReady() == false, "a Parakeet run collects no clips for it")
        let analysis = try await speakers.analyze(url: try audio(seconds: 70), words: words, allowDownload: false) { _ in }
        let prefix = try #require(Self.runPrefix(analysis))
        #expect(analysis.turns.map(\.speakerID).uniqued() == [prefix + "1", prefix + "2"])
        #expect(analysis.prints.isEmpty && !analysis.printsReady)
        #expect(engines.printRequests.isEmpty, "CAM++ never loads unchecked")
        #expect(ModelCatalog.voiceprint.ready(in: root), "nothing is removed")

        unreadable.withLock { $0 = false }
        #expect(await speakers.streamingEngines() != nil)
        #expect(await speakers.printsReady())
    }

    @Test(arguments: [Int64(0), 25_190, 50_380])
    func aFailedWindowCannotLabelTheRestOfTheRecording(failAt: Int64) async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try install(ModelCatalog.diarization)
        try install(ModelCatalog.voiceprint)
        let engines = FakeSpeakerEngines(failAt: failAt, turns: Self.twoSpeakers)
        let speakers = analyzer(engines)
        let fractions = Mutex<[Double]>([])
        await #expect(throws: JobFailure.speakers) {
            try await speakers.analyze(url: try audio(seconds: 70), words: words, allowDownload: false) { event in
                if case .analyzing(let fraction) = event { fractions.withLock { $0.append(fraction) } }
            }
        }
        #expect(fractions.withLock { $0.count } == Int(failAt / 25_190))
        #expect(engines.printRequests.isEmpty, "A partial analysis must never match saved voices")
    }

    @Test func aQuietWindowIsStillASuccessfulAnalysis() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try install(ModelCatalog.diarization)
        let engines = FakeSpeakerEngines { start, duration in
            start == 25_190 ? [] : Self.twoSpeakers(start, duration)
        }
        let result = try await analyzer(engines).analyze(
            url: try audio(seconds: 70), words: words, allowDownload: false
        ) { _ in }
        #expect(result.turns.first?.start == 0)
        #expect(result.turns.last?.end == 70)
        #expect(result.turns.allSatisfy { $0.end <= 26.19 || $0.start >= 51.38 })
    }

    @Test func aBuildWithoutTheRuntimeHasNoSpeakerModels() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try install(ModelCatalog.diarization)
        try install(ModelCatalog.voiceprint)
        let speakers = analyzer(FakeSpeakerEngines(turns: Self.twoSpeakers), linked: false)
        #expect(await speakers.modelStatus() == .unsupported)
        #expect(await speakers.streamingEngines() == nil)
        await #expect(throws: JobFailure.model) {
            try await speakers.analyze(url: try audio(seconds: 30), words: words, allowDownload: true) { _ in }
        }
    }

    @Test func theEnginesRunOnTheSpeechThread() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try install(ModelCatalog.diarization)
        let engines = try #require(await analyzer(FakeSpeakerEngines(turns: Self.twoSpeakers)).streamingEngines())
        #expect(try await engines.run { Thread.current.name } == "Zirmeto speech")
    }
}

private extension Array where Element: Hashable {
    func uniqued() -> [Element] {
        var seen: Set<Element> = []
        return filter { seen.insert($0).inserted }
    }
}
