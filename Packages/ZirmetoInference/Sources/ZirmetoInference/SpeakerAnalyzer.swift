import AVFoundation
import ZirmetoCore
import ZirmetoEngine
import ZirmetoNotebook
import Synchronization

/// Android's speaker pipeline over the native runtime (`SpeakerRuntime`, ZirmetoSherpa's in the app): streaming
/// Sortformer and CAM++ from the catalog's pinned files (`SpeakerModels`).
///
/// - **During a Parakeet decode** the job asks for `streamingEngines()` and tells each window's speakers apart on the
///   transcriber's inference thread (`WindowSpeakers`).
/// - **After the words** (Cohere, Apple Speech or a speakers-only job) `analyze` reads the whole file as 16 kHz
///   mono floats in the job's 28 s windows with 2 s overlap, gives each window to the same `WindowSpeakers` with the
///   transcript's words that fall in it, and makes a CAM++ print per speaker from the voice clips (kept in memory: at
///   most 45 s per speaker). It runs on the speech inference thread, one native body at a time.
/// - **Beside Cohere's words** `listen` runs only the diarizer over the same windows, on the speakers' own thread. Once
///   the words are there, `analyze` with what it heard gives them to the same `WindowSpeakers`, which gets the saved
///   turns in place of a diarizer, and makes the prints.
/// - **During a Cohere recording** `recordingEngines()` gives the diarizer to `RecordingSpeakerFollower`, which hears the
///   same windows of the growing file behind the words and saves how far it got (`RecordedSpeakers`). `analyze` and
///   `listen` go on from there when every one of those windows has the same samples in the finished file, else they
///   hear the whole file.
/// - **Models.** Installed through the shared `PinnedModelInstaller` from the model host (Range and If-Range resume,
///   both SHA-256 pins, the redirect policy), each file as seekable Zstandard. A build without the native runtime
///   reports them unsupported.
/// - **Check (D16 §4).** Before the first load in each session the diarizer and CAM++ are hashed against their pins
///   (`ModelVerifier`) on the inference thread, never on the cooperative pool, stopped by a cancel flag. A file that
///   differs retires its revision. Without the diarizer `streamingEngines` gives none (the job shows every word as one
///   voice, TX_ONE_VOICE, and the next run downloads it again) and `analyze` fails with `DOWNLOAD_FILE_CHECK_FAILED`
///   (Download again installs it again); without CAM++ the speakers are told apart and nobody is named. A file that
///   cannot be read retires nothing and is never loaded: a diarizer gives no engines and fails `analyze` with `MODEL`
///   (a download would change nothing), and a CAM++ is left out (`printsReady` false) until a later check reads it.
public struct SpeakerAnalyzer: SpeakerAnalyzing {
    public let models: SpeakerModels
    private let runtime: SpeakerRuntime
    private let thread: InferenceThread
    private let listenThread: InferenceThread
    private let availableMemory: @Sendable () -> Int64?
    private let session = Session()
    private let fileThreads: @Sendable () async -> Int32

    /// What this analyzer's checks found in this process.
    private final class Session: Sendable {
        private let unreadable = Mutex(false)
        /// Whether the last check of CAM++ could not read it.
        var voiceprintUnreadable: Bool {
            get { unreadable.withLock { $0 } }
            set { unreadable.withLock { $0 = newValue } }
        }
    }

    public init(models: SpeakerModels, runtime: SpeakerRuntime,
                isCharging: @escaping @MainActor @Sendable () -> Bool = { false },
                availableMemory: @escaping @Sendable () -> Int64? = TranscriptionJob.availableMemory) {
        self.init(models: models, runtime: runtime, availableMemory: availableMemory, thread: .speech) {
            let charging = await isCharging()
            let info = ProcessInfo.processInfo
            return Self.finalThreads(charging: charging, lowPower: info.isLowPowerModeEnabled,
                                     thermal: info.thermalState, activeProcessors: info.activeProcessorCount)
        }
    }

    /// The most workers beside the words. On an A14 a fourth took more processor time and the job was no faster.
    static let threadsBesideWords: Int32 = 3

    /// The extra CPU time is worthwhile only on external power, with room for four workers.
    /// Choose once per file before queuing on the inference thread.
    /// The streaming engines used for recording and checkpoint restores keep two workers.
    static func finalThreads(charging: Bool, lowPower: Bool, thermal: ProcessInfo.ThermalState,
                             activeProcessors: Int) -> Int32 {
        guard charging, !lowPower, activeProcessors >= 4 else { return 2 }
        return thermal == .nominal || thermal == .fair ? 4 : 2
    }

    init(models: SpeakerModels, runtime: SpeakerRuntime, availableMemory: @escaping @Sendable () -> Int64?,
         thread: InferenceThread, listenThread: InferenceThread = .speakers,
         fileThreads: @escaping @Sendable () async -> Int32 = { 2 }) {
        self.fileThreads = fileThreads; self.listenThread = listenThread
        self.models = models; self.runtime = runtime; self.availableMemory = availableMemory; self.thread = thread
    }

    public var modelInstallBytes: Int64 { models.installBytes }

    public func modelStatus() async -> ModelPartStatus { models.status(linked: runtime.linked) }

    public func refreshModelStatus() async -> ModelPartStatus { await models.refresh(linked: runtime.linked) }

    public func installModels(progress: @escaping @Sendable (InstallProgress) -> Void) async throws {
        guard runtime.linked else { return }
        try await models.install(progress: progress)
    }

    /// Whether CAM++ can name speakers: installed, and not found unreadable by this session's last check.
    public func printsReady() async -> Bool { runtime.linked && models.printsReady && !session.voiceprintUnreadable }

    public func streamingEngines() async -> (any SpeakerEngines)? {
        guard runtime.linked, models.diarizerReady else { return nil }
        guard let checked = try? await checkModels(), checked.diarizer == .passed else { return nil }
        return Engines(runtime: runtime, diarizer: models.diarizer, voiceprint: models.voiceprint,
                       thread: thread, diarizerThreads: 2, turnPolicy: .standard)
    }

    public func recordingEngines() async -> (any SpeakerEngines)? {
        guard runtime.linked, models.diarizerReady,
              (try? await checkModels(on: .recording))?.diarizer == .passed else { return nil }
        return Engines(runtime: runtime, diarizer: models.diarizer, voiceprint: models.voiceprint,
                       thread: .recording, diarizerThreads: 2, turnPolicy: .shortReplies)
    }

    /// The per-session check of the speaker models: the diarizer's result, and CAM++'s (`.failed` when it is not
    /// installed or was not checked because the diarizer did not pass).
    struct Checked: Equatable, Sendable {
        var diarizer: Check
        var voiceprint: Check
    }

    /// One model's check. `.failed` is a file that differs (the revision is retired, so the model reads as not
    /// installed) or a model that is not installed; `.unreadable` a file that could not be read, which retires nothing.
    enum Check: Equatable, Sendable { case passed, failed, unreadable }

    /// Checks the diarizer and CAM++ once a session, on an inference thread; CAM++ only after a diarizer that passed.
    /// Records whether CAM++ was unreadable, so `printsReady` leaves it out until a check reads it. Throws
    /// `CancellationError` when the task is cancelled.
    func checkModels(on other: InferenceThread? = nil) async throws -> Checked {
        let verifier = models.repository.verifier, root = models.root
        let cancel = CancelFlag(), thread = other ?? self.thread
        let checked = try await withTaskCancellationHandler {
            try await thread.run {
                let cancelled = { cancel.isSet }
                let diarizer = try Self.check(ModelCatalog.diarization, verifier, root, cancelled)
                let voiceprint = diarizer == .passed && ModelCatalog.voiceprint.ready(in: root)
                    ? try Self.check(ModelCatalog.voiceprint, verifier, root, cancelled) : .failed
                return Checked(diarizer: diarizer, voiceprint: voiceprint)
            }
        } onCancel: {
            cancel.set()
        }
        if checked.diarizer == .passed { session.voiceprintUnreadable = checked.voiceprint == .unreadable }
        return checked
    }

    /// `model`'s check; a file that cannot be read is `.unreadable` and removes nothing.
    private static func check(_ model: ModelDescriptor, _ verifier: ModelVerifier, _ root: URL,
                              _ cancelled: () -> Bool) throws -> Check {
        do { return try verifier.verify(model, in: root, cancelled: cancelled) ? .passed : .failed } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .unreadable
        }
    }

    public func analyze(url: URL, words: [Word], allowDownload: Bool,
                        progress: @escaping @Sendable (SpeakerAnalysisEvent) -> Void) async throws -> SpeakerAnalysis {
        guard runtime.linked else { throw JobFailure.model }
        if !models.diarizerReady || !models.printsReady {
            // Without CAM++ the speakers are still told apart; without the diarizer nothing can be.
            if allowDownload {
                progress(.preparingModels(.downloading(nil)))
                try await models.install { progress(.preparingModels($0)) }
            } else if !models.diarizerReady {
                throw SpeakerAnalysisError.needsConsent
            }
        }
        guard models.diarizerReady else { throw JobFailure.model }
        let checked = try await checkModels()
        switch checked.diarizer {
        case .passed: break
        // A diarizer that fails its check is removed: Download again installs it again.
        case .failed: throw SpeakerAnalysisError.download(.fileCheckFailed, requiredFreeBytes: 0)
        // One that cannot be read is still installed: a download would change nothing.
        case .unreadable: throw JobFailure.model
        }
        let engines = Engines(runtime: runtime, diarizer: models.diarizer, voiceprint: models.voiceprint,
                              thread: thread, diarizerThreads: await fileThreads(), turnPolicy: .shortReplies)
        let printsReady = models.printsReady && checked.voiceprint == .passed, memory = availableMemory
        let cancel = CancelFlag()
        return try await withTaskCancellationHandler {
            try await thread.run {
                try Self.goingOn(from: url, engines, memory: memory, again: { progress(.alreadyHeard(0)) }) { engines in
                    try Self.wholeFile(url, words: words, engines: engines, printsReady: printsReady,
                                       memory: memory, cancel: cancel, progress: progress)
                }
            }
        } onCancel: {
            cancel.set()
        }
    }

    public func listen(url: URL, mayRun: @escaping @Sendable () -> Bool,
                       progress: @escaping @Sendable (Double) -> Void) async throws -> HeardSpeakers? {
        guard runtime.linked, models.diarizerReady,
              try await checkModels(on: listenThread).diarizer == .passed else { return nil }
        let engines = Engines(runtime: runtime, diarizer: models.diarizer, voiceprint: models.voiceprint,
                              thread: listenThread, diarizerThreads: min(Self.threadsBesideWords, await fileThreads()),
                              turnPolicy: .shortReplies)
        let memory = availableMemory, cancel = CancelFlag()
        return try await withTaskCancellationHandler {
            try await listenThread.run {
                try Self.goingOn(from: url, engines, memory: memory, again: {}) { engines in
                    try Self.hear(url, engines: engines, memory: memory, cancel: cancel, mayRun: mayRun, progress: progress)
                }
            }
        } onCancel: {
            cancel.set()
        }
    }

    public func analyze(url: URL, words: [Word], heard: HeardSpeakers) async throws -> SpeakerAnalysis {
        let checked = try await checkModels()
        let engines = Engines(runtime: runtime, diarizer: models.diarizer, voiceprint: models.voiceprint,
                              thread: thread, diarizerThreads: heard.diarizerThreads, turnPolicy: heard.turnPolicy)
        let printsReady = models.printsReady && checked.voiceprint == .passed, memory = availableMemory
        let cancel = CancelFlag()
        return try await withTaskCancellationHandler {
            try await thread.run {
                try Self.wholeFile(url, words: words, engines: engines, heard: heard, printsReady: printsReady,
                                   memory: memory, cancel: cancel) { _ in }
            }
        } onCancel: {
            cancel.set()
        }
    }

    // MARK: - The whole file

    static let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(ZirmetoNotebook.Limits.asrRate),
                                      channels: 1, interleaved: false)!

    /// `body` with the speakers heard while the file at `url` was recorded, if there are any. When they do not fit the
    /// file or cannot be continued, `body` runs once more without them, after `again`; not while the memory for a
    /// diarizer is missing.
    private static func goingOn<Value>(from url: URL, _ engines: Engines, memory: @escaping @Sendable () -> Int64?,
                                       again: () -> Void, _ body: (Engines) throws -> Value) throws -> Value {
        guard let recorded = RecordedSpeakers.load(from: RecordedSpeakers.defaultURL(forAudioURL: url)) else {
            return try body(engines)
        }
        var resumed = engines
        resumed.recorded = recorded
        resumed.memory = memory
        do { return try body(resumed) } catch is CancellationError { throw CancellationError() } catch {
            guard SpeakerMemory.allows(availableBytes: memory(), SpeakerMemory.beforeDiarizerBytes) else {
                throw JobFailure.memory
            }
            again()
            return try body(engines)
        }
    }

    /// The whole-file analysis, on the inference thread: windows of `SpeakerBudget.fileWindowSamples`
    /// (27.19 s, the last 2 s carried into the next), each with the words that overlap it on its own clock. Its speaker
    /// ids begin with
    /// `prefix`, fresh for every analysis (`WindowSpeakers.freshPrefix()`), so a new analysis never reuses an earlier
    /// run's ids and none of their names or saved voices land on its speakers (D56, D59 as amended). With `heard` the
    /// turns are those, and the file is read only for the voice clips.
    static func wholeFile(_ url: URL, words: [Word], engines: Engines, heard: HeardSpeakers? = nil, printsReady: Bool,
                          prefix: String = WindowSpeakers.freshPrefix(),
                          memory: @escaping @Sendable () -> Int64?, cancel: CancelFlag,
                          progress: (SpeakerAnalysisEvent) -> Void) throws -> SpeakerAnalysis {
        if let heard, !printsReady {
            return SpeakerAnalysis(turns: heard.turns.map { $0.speakerTurn(prefix: prefix) }, prints: [], transcript: nil,
                                   elapsedMs: heard.elapsedMs, streaming: true, printsReady: false,
                                   diarizerThreads: heard.diarizerThreads, turnPolicy: heard.turnPolicy)
        }
        let clips: MemoryClips? = printsReady ? MemoryClips() : nil
        // Saved turns load no model, so they need no memory for one.
        let speakers = if let heard {
            try WindowSpeakers(engines: HeardEngines(heard: heard), clips: clips, prefix: prefix)
        } else {
            try WindowSpeakers(engines: engines, clips: clips, prefix: prefix, availableMemory: memory)
        }
        defer { speakers.close() }
        let plain = words.map { Word("", $0.startMs, $0.endMs, $0.text) }
        let recorded = engines.recorded?.windows.count ?? 0
        var windows = 0
        try eachWindow(url, cancel: cancel, progress: { fraction in
            guard windows >= recorded else { return }
            progress(windows == recorded ? .alreadyHeard(fraction) : .analyzing(fraction))
        }) { audio, startMs in
            let endMs = startMs + audio.durationMs
            let inside = plain.filter { $0.endMs > startMs && $0.startMs < endMs }.map {
                Word("", max($0.startMs, startMs) - startMs, min($0.endMs, endMs) - startMs, $0.text)
            }
            _ = try speakers.window(audio, startMs: startMs, words: Transcript(inside))
            try cancel.check()
            // WindowSpeakers keeps a live transcript going after a failure. Here the
            // words are already safe. A partial set of turns would attribute the
            // entire unread tail to the last speaker we happened to hear.
            guard !speakers.failed else { throw JobFailure.speakers }
            windows += 1
        }
        // More windows than the file has are of another recording.
        guard windows >= recorded else { throw JobFailure.speakers }
        var prints: [SpeakerPrint] = []
        if let clips, !speakers.clipWindows.isEmpty, SpeakerMemory.allows(availableBytes: memory(), SpeakerMemory.beforePrintsBytes) {
            // Best effort: without prints the speakers are still told apart, and nobody is named from a saved voice.
            let made = try? CheckedPrints.check(engines.prints(clips, windows: speakers.clipWindows) { try cancel.check() })
            try cancel.check()
            prints = (made ?? [:]).sorted { $0.key < $1.key }.map {
                SpeakerPrint(speakerID: $0.key, model: VoiceprintModel.sha256, vector: $0.value.vector,
                             speechSeconds: $0.value.seconds)
            }
        }
        return SpeakerAnalysis(turns: speakers.turns.map { $0.speakerTurn(prefix: speakers.prefix) }, prints: prints, transcript: nil,
                               elapsedMs: speakers.elapsedMs, streaming: true, printsReady: printsReady,
                               diarizerThreads: engines.diarizerThreads, turnPolicy: engines.turnPolicy)
    }

    /// The diarizer alone over the windows of `wholeFile`, on the calling thread. While `mayRun` is false it waits
    /// between windows, its state untouched; a cancel ends the wait.
    static func hear(_ url: URL, engines: Engines, memory: () -> Int64?, cancel: CancelFlag, mayRun: () -> Bool,
                     progress: (Double) -> Void) throws -> HeardSpeakers {
        func waitForTurn() throws {
            try cancel.check()
            while !mayRun() {
                Thread.sleep(forTimeInterval: 0.05)
                try cancel.check()
            }
        }
        try waitForTurn()
        guard SpeakerMemory.allows(availableBytes: memory(), SpeakerMemory.beforeDiarizerBytes) else { throw JobFailure.memory }
        let diarizer = try engines.openDiarizer(restored: nil)
        var windows: [[DiarizerTurn]] = []
        try eachWindow(url, cancel: cancel, progress: progress) { audio, startMs in
            try waitForTurn()
            windows.append(try diarizer.process(audio, startMs: startMs))
        }
        guard windows.count >= engines.recorded?.windows.count ?? 0 else { throw JobFailure.speakers }
        return HeardSpeakers(windows: windows, turns: diarizer.turns, elapsedMs: diarizer.elapsedMs,
                             diarizerThreads: engines.diarizerThreads, turnPolicy: engines.turnPolicy)
    }

    /// Gives `body` the file's windows in order, each with its start on the recording clock, and `progress` the
    /// fraction read after each.
    private static func eachWindow(_ url: URL, cancel: CancelFlag, progress: (Double) -> Void,
                                   body: (PcmAudio, _ startMs: Int64) throws -> Void) throws {
        let reader: FileReader
        do { reader = try FileReader(url: url, from: 0, to: format, downmix: true, checkCancellation: cancel.check) }
        catch is CancellationError { throw CancellationError() } catch { throw JobFailure.open }
        let totalSamples = max(1, Int64((reader.duration * Double(format.sampleRate)).rounded()))
        let windowSamples = SpeakerBudget.fileWindowSamples, overlap = IncrementalTranscript.overlapSamples
        let rate = Int64(format.sampleRate)
        var window: [Float] = []
        window.reserveCapacity(windowSamples)
        var start: Int64 = 0
        var decodedEnd: Int64 = 0
        func process() throws {
            try cancel.check()
            try body(PcmAudio(window, sampleRate: Int(rate)), start * 1000 / rate)
            try cancel.check()
            decodedEnd = start + Int64(window.count)
            progress(min(1, Double(decodedEnd) / Double(totalSamples)))
        }
        while let (buffer, _) = reader.nextBuffer() {
            try cancel.check()
            let count = Int(buffer.frameLength)
            var samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: count)[...]
            while !samples.isEmpty {
                let n = min(windowSamples - window.count, samples.count)
                window.append(contentsOf: samples.prefix(n))
                samples = samples.dropFirst(n)
                if window.count == windowSamples {
                    try process()
                    window = Array(window.suffix(overlap))
                    start += Int64(windowSamples - overlap)
                }
            }
        }
        guard reader.failure == nil, reader.reachedEnd else { throw JobFailure.open }
        // An exact window end leaves just its overlap, which was analysed already.
        if start + Int64(window.count) > decodedEnd, !window.isEmpty { try process() }
        try cancel.check()
    }

    // MARK: - Engines

    /// The native models of the installed files, on the speech inference thread.
    struct Engines: SpeakerEngines {
        let runtime: SpeakerRuntime
        let diarizer: URL
        let voiceprint: URL
        let thread: InferenceThread
        let diarizerThreads: Int32
        let turnPolicy: Diarization.TurnPolicy
        /// What was heard during the recording: a new diarizer goes on from it.
        var recorded: RecordedSpeakers?
        /// Asked when that diarizer loads, which is after the recorded windows have been compared.
        var memory: @Sendable () -> Int64? = { nil }

        func openDiarizer(restored: DiarizerState?) throws -> any StreamingDiarizer {
            guard restored == nil, let recorded else {
                return try runtime.makeDiarizer(diarizer, restored, diarizerThreads, turnPolicy)
            }
            return ResumedDiarizer(recorded) { state in
                guard SpeakerMemory.allows(availableBytes: memory(), SpeakerMemory.beforeDiarizerBytes) else {
                    throw JobFailure.memory
                }
                return try runtime.makeDiarizer(diarizer, state, diarizerThreads, turnPolicy)
            }
        }

        func prints(_ audio: any PcmSource, windows: [String: [PrintWindow]],
                    active: () throws -> Void) throws -> [String: Voiceprint] {
            try runtime.prints(voiceprint, audio, windows, active)
        }

        func run<Value: Sendable>(_ body: @escaping @Sendable () throws -> Value) async throws -> Value {
            try await thread.run(body)
        }
    }
}

/// Gives `WindowSpeakers` the turns `SpeakerAnalyzer.listen` heard in place of a diarizer.
private struct HeardEngines: SpeakerEngines {
    let heard: HeardSpeakers

    func openDiarizer(restored: DiarizerState?) throws -> any StreamingDiarizer { HeardDiarizer(heard) }

    func prints(_ audio: any PcmSource, windows: [String: [PrintWindow]],
                active: () throws -> Void) throws -> [String: Voiceprint] { throw JobFailure.model }

    func run<Value: Sendable>(_ body: @escaping @Sendable () throws -> Value) async throws -> Value {
        throw JobFailure.model
    }
}

private final class HeardDiarizer: StreamingDiarizer {
    private let heard: HeardSpeakers
    private var next = 0

    init(_ heard: HeardSpeakers) { self.heard = heard }

    var turns: [DiarizerTurn] { heard.turns }
    var elapsedMs: Int64 { heard.elapsedMs }
    var state: DiarizerState { DiarizerState(cache: [], elapsedMs: heard.elapsedMs, turns: heard.turns) }

    func process(_ audio: PcmAudio, startMs: Int64) throws -> [DiarizerTurn] {
        // Another number of windows means the file is not the one that was heard.
        guard next < heard.windows.count else { throw JobFailure.speakers }
        defer { next += 1 }
        return heard.windows[next]
    }
}
