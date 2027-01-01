import AVFoundation
import ZirmetoCore
import ZirmetoEngine
import ZirmetoNotebook
import ZirmetoWhistle
import Foundation
import Synchronization

/// Resource and lifecycle signals inspected by `CAFPrefixPrecomputer` before starting and before every committed block.
public struct PrecomputePressure: Sendable {
    /// Why recording-time live transcription paused or yielded.
    public enum YieldReason: Hashable, Sendable {
        case cancelled
        case backgrounded
        case thermal
        case lowPowerMode
        case physicalMemoryFloor
        case lowMemoryHeadroom
        case foregroundJob
    }

    /// Minimum reported physical memory for recording-time live transcription (D75.1 3 GB iOS device class floor,
    /// matching `WhistleCapability.bundled`).
    public static let minimumPhysicalMemoryBytes: UInt64 = 2 << 30

    public var isAppActive: @Sendable () -> Bool
    public var thermalState: @Sendable () -> ProcessInfo.ThermalState
    public var availableMemory: @Sendable () -> Int64?
    public var hasForegroundSavedJob: @Sendable () -> Bool
    public var isLowPowerModeEnabled: @Sendable () -> Bool
    public var physicalMemory: @Sendable () -> UInt64
    public var isMemoryWarningActive: @Sendable () -> Bool

    public init(
        isAppActive: @escaping @Sendable () -> Bool = { true },
        thermalState: @escaping @Sendable () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState },
        availableMemory: @escaping @Sendable () -> Int64? = TranscriptionJob.availableMemory,
        hasForegroundSavedJob: @escaping @Sendable () -> Bool = { false },
        isLowPowerModeEnabled: @escaping @Sendable () -> Bool = { ProcessInfo.processInfo.isLowPowerModeEnabled },
        physicalMemory: @escaping @Sendable () -> UInt64 = { ProcessInfo.processInfo.physicalMemory },
        isMemoryWarningActive: @escaping @Sendable () -> Bool = { false }
    ) {
        self.isAppActive = isAppActive
        self.thermalState = thermalState
        self.availableMemory = availableMemory
        self.hasForegroundSavedJob = hasForegroundSavedJob
        self.isLowPowerModeEnabled = isLowPowerModeEnabled
        self.physicalMemory = physicalMemory
        self.isMemoryWarningActive = isMemoryWarningActive
    }

    public func yieldReason(
        minMemoryBytes: Int64? = nil,
        minPhysicalMemoryBytes: UInt64? = nil
    ) -> YieldReason? {
        if Task.isCancelled { return .cancelled }
        if !isAppActive() { return .backgrounded }
        if thermalState().rawValue >= ProcessInfo.ThermalState.serious.rawValue { return .thermal }
        if isLowPowerModeEnabled() { return .lowPowerMode }
        let floor = minPhysicalMemoryBytes ?? Self.minimumPhysicalMemoryBytes
        if physicalMemory() < floor { return .physicalMemoryFloor }
        if hasForegroundSavedJob() { return .foregroundJob }
        if let minMemoryBytes, let free = availableMemory(), free > 0, free < minMemoryBytes {
            return .lowMemoryHeadroom
        }
        return nil
    }

    public func shouldYield(
        minMemoryBytes: Int64? = nil,
        minPhysicalMemoryBytes: UInt64? = nil
    ) -> Bool {
        yieldReason(minMemoryBytes: minMemoryBytes, minPhysicalMemoryBytes: minPhysicalMemoryBytes) != nil
    }

    /// Whether opportunistic live CAM++ voiceprint matching is permitted (`D-1367` / `D-1370`):
    /// foreground, thermal `< .serious`, not Low Power Mode, `>= 3.25 GiB` RAM, no foreground saved job,
    /// and `os_proc_available_memory() >= SpeakerMemory.beforePrintsBytes` (`200 MiB`).
    public func allowsLiveVoiceprints() -> Bool {
        yieldReason(
            minMemoryBytes: SpeakerMemory.beforePrintsBytes,
            minPhysicalMemoryBytes: SpeechCapability.minimumPhysicalMemory
        ) == nil
    }

    /// Whether live streaming Sortformer diarization is permitted (`D-1367` / `D-1370`):
    /// foreground, thermal `< .serious`, not Low Power Mode, `>= 3.25 GiB` RAM, no foreground saved job,
    /// and `os_proc_available_memory() >= SpeakerMemory.beforeDiarizerBytes` (`400 MiB`).
    public func allowsLiveDiarization() -> Bool {
        yieldReason(
            minMemoryBytes: SpeakerMemory.beforeDiarizerBytes,
            minPhysicalMemoryBytes: SpeechCapability.minimumPhysicalMemory
        ) == nil
    }
}

/// Thread-safe, epoch-stamped wake signal for pausing/resuming the follower loop without fixed sleeps.
final class WakeSignal: Sendable {
    private enum Waiter: Sendable {
        case pending
        case waiting(CheckedContinuation<Void, Never>)
    }

    private struct State: Sendable {
        var epoch: UInt64 = 0
        var waiters: [UInt64: Waiter] = [:]
        var nextID: UInt64 = 1
    }

    private let lock = Mutex(State())

    func currentEpoch() -> UInt64 {
        lock.withLock { $0.epoch }
    }

    func signal() {
        let continuations: [CheckedContinuation<Void, Never>] = lock.withLock { s in
            s.epoch &+= 1
            let pending: [CheckedContinuation<Void, Never>] = s.waiters.values.compactMap {
                if case .waiting(let cont) = $0 { return cont }
                return nil
            }
            s.waiters.removeAll(keepingCapacity: true)
            return pending
        }
        for cont in continuations {
            cont.resume()
        }
    }

    func wait(
        since epoch: UInt64,
        timeout: Duration,
        cancel: CancelFlag,
        beforeRegister: (@Sendable () -> Void)? = nil,
        scheduleTimeout: (@Sendable (@escaping @Sendable () -> Void) -> Task<Void, Never>)? = nil
    ) async {
        if cancel.isSet || Task.isCancelled { return }
        let waiterID: UInt64? = lock.withLock { s in
            if cancel.isSet || Task.isCancelled || s.epoch != epoch {
                return nil
            }
            let id = s.nextID
            s.nextID &+= 1
            s.waiters[id] = .pending
            return id
        }
        guard let waiterID else { return }

        let fireTimeout: @Sendable () -> Void = { [weak self] in
            self?.resumeWaiter(id: waiterID)
        }
        let timer: Task<Void, Never>
        if let scheduleTimeout {
            timer = scheduleTimeout(fireTimeout)
        } else {
            timer = Task.detached(priority: .utility) {
                try? await Task.sleep(for: timeout)
                fireTimeout()
            }
        }
        defer {
            timer.cancel()
            lock.withLock { _ = $0.waiters.removeValue(forKey: waiterID) }
        }

        beforeRegister?()

        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let resumeImmediately: Bool = lock.withLock { s in
                    guard case .pending = s.waiters[waiterID] else {
                        // Already woken by signal(), timeout, or cancellation before registration.
                        return true
                    }
                    if cancel.isSet || Task.isCancelled || s.epoch != epoch {
                        s.waiters.removeValue(forKey: waiterID)
                        return true
                    }
                    s.waiters[waiterID] = .waiting(cont)
                    return false
                }
                if resumeImmediately {
                    cont.resume()
                }
            }
        } onCancel: {
            self.resumeWaiter(id: waiterID)
        }
    }

    private func resumeWaiter(id: UInt64) {
        let cont: CheckedContinuation<Void, Never>? = lock.withLock { s in
            guard let entry = s.waiters.removeValue(forKey: id) else { return nil }
            if case .waiting(let cont) = entry { return cont }
            return nil
        }
        cont?.resume()
    }
}

/// Read-only `.caf` prefix checkpoint runner (`transcribeWhileRecording`, `D-1123`).
///
/// - Never touches `AVAudioRecorder` or capture threads; opens `capture.caf` strictly read-only via `LiveCAFReader`
///   off the main actor at `.utility` priority, staying safely behind the writer cursor.
/// - Reuses the exact Parakeet (`IncrementalTranscript` + `ParakeetDecode` + `WindowSpeakers` + `clips.pcm`) and
///   Whistle (`WhistleResampler` + `WhistleVAD` + `WhistleSpeechGate` + `WhistlePipelineState`) pipelines, writing
///   standard prefix-verified `work/checkpoint.json` + `work/clips.pcm` checkpoints so post-Stop `TranscriptionJob`
///   resumes in O(1) from the last committed boundary.
/// - Cohere retains only raw, complete span results. Finalization replays the detector on the saved CAF.
/// - `recordingSpeakers` gives the diarizer that hears the speakers whenever Cohere's words have caught up
///   (`RecordingSpeakerFollower`); nil leaves them for after Stop.
/// - Yields immediately on pause, interruption, route change, backgrounding, thermal `>= .serious`, low headroom,
///   or `NativeBudget` preemption.
/// - In `recordOnly` or `afterStop` mode, allocates zero native models and spawns zero workers.
public final class CAFPrefixPrecomputer: RecordingPrecomputing, Sendable {
    public struct ParakeetEngine: Sendable {
        public var models: ParakeetTranscriber.Models
        public var runtime: SpeechRuntime
        public var speakerEngines: (@Sendable () async -> (any SpeakerEngines)?)?
        public var identifySpeakers: @Sendable () -> Bool
        public var printsReady: @Sendable () async -> Bool
        public var drafts: DraftNamesStore?
        public var liveVoices: (@Sendable () -> [SavedVoice])?
        public var automaticallyNameVoices: @Sendable () -> Bool

        public init(
            models: ParakeetTranscriber.Models,
            runtime: SpeechRuntime,
            speakerEngines: (@Sendable () async -> (any SpeakerEngines)?)? = nil,
            identifySpeakers: @escaping @Sendable () -> Bool = { true },
            printsReady: @escaping @Sendable () async -> Bool = { true },
            drafts: DraftNamesStore? = nil,
            liveVoices: (@Sendable () -> [SavedVoice])? = nil,
            automaticallyNameVoices: @escaping @Sendable () -> Bool = { false }
        ) {
            self.models = models
            self.runtime = runtime
            self.speakerEngines = speakerEngines
            self.identifySpeakers = identifySpeakers
            self.printsReady = printsReady
            self.drafts = drafts
            self.liveVoices = liveVoices
            self.automaticallyNameVoices = automaticallyNameVoices
        }
    }

    public struct WhistleEngine: Sendable {
        public var acceptance: @Sendable () -> WhistleCapability
        public var bundle: Bundle
        var backend: WhistleSessionBackend
        var skipBundleVerification: Bool

        public init(acceptance: @escaping @Sendable () -> WhistleCapability, bundle: Bundle = .main) {
            self.acceptance = acceptance
            self.bundle = bundle
            self.backend = .live
            self.skipBundleVerification = false
        }

        init(acceptance: @escaping @Sendable () -> WhistleCapability, bundle: Bundle = .main,
             backend: WhistleSessionBackend, skipBundleVerification: Bool) {
            self.acceptance = acceptance
            self.bundle = bundle
            self.backend = backend
            self.skipBundleVerification = skipBundleVerification
        }
    }

    public enum EngineChoice: Sendable {
        case parakeet(ParakeetEngine)
        case whistle(WhistleEngine)
        case cohere(CohereTranscriber)
        case none
    }

    private struct ActiveState: Sendable {
        var generation: UInt64 = 0
        var noteID: UUID?
        var task: Task<Void, Never>?
        var cancelFlag: CancelFlag?
        var finishingRecording = false
    }

    /// Default cadence (in seconds of processed audio) between periodic Whistle precompute checkpoint disk writes
    /// (`D111` §4). Pending settled state is always flushed immediately on Pause, Stop, Yield, or clean pass exit.
    public static let defaultWhistleCheckpointIntervalSeconds: UInt64 = 10

    private let checkpoints: any CheckpointStoring
    private let budget: NativeBudget
    private let mode: @Sendable () -> TranscriptionMode
    private let engine: @Sendable () -> EngineChoice
    private let pressure: PrecomputePressure
    private let recordingSpeakers: (@Sendable () async -> (any SpeakerEngines)?)?
    private let safetyMarginFrames: UInt64
    private let pollInterval: Duration
    private let whistleCheckpointIntervalSeconds: UInt64
    private let onCheckpointSaved: (@Sendable (UUID, CheckpointState) -> Void)?
    private let onLiveWords: (@Sendable (UUID, [DraftWord], SpeechRecognizer) -> Void)?
    private let onPressureStateChanged: (@Sendable (UUID, PrecomputePressure.YieldReason?) -> Void)?
    private let onBeginAudioWork: (@Sendable () async -> Void)?
    private let onEndAudioWork: (@Sendable () async -> Void)?
    private let wakeSignal = WakeSignal()
    private let state = Mutex(ActiveState())
    /// The recording whose speakers wait for Stop, because memory ran low with the diarizer loaded or it failed.
    private let speakersLeftForStop = Mutex<UUID?>(nil)

    public init(
        checkpoints: any CheckpointStoring,
        budget: NativeBudget = .shared,
        mode: @escaping @Sendable () -> TranscriptionMode,
        engine: @escaping @Sendable () -> EngineChoice,
        pressure: PrecomputePressure = PrecomputePressure(),
        recordingSpeakers: (@Sendable () async -> (any SpeakerEngines)?)? = nil,
        safetyMarginFrames: UInt64 = LiveCAFReader.defaultSafetyMarginFrames,
        pollInterval: Duration = .milliseconds(500),
        whistleCheckpointIntervalSeconds: UInt64 = defaultWhistleCheckpointIntervalSeconds,
        onCheckpointSaved: (@Sendable (UUID, CheckpointState) -> Void)? = nil,
        onLiveWords: (@Sendable (UUID, [DraftWord], SpeechRecognizer) -> Void)? = nil,
        onPressureStateChanged: (@Sendable (UUID, PrecomputePressure.YieldReason?) -> Void)? = nil,
        onBeginAudioWork: (@Sendable () async -> Void)? = nil,
        onEndAudioWork: (@Sendable () async -> Void)? = nil
    ) {
        self.checkpoints = checkpoints
        self.budget = budget
        self.mode = mode
        self.engine = engine
        self.pressure = pressure
        self.recordingSpeakers = recordingSpeakers
        self.safetyMarginFrames = safetyMarginFrames
        self.pollInterval = pollInterval
        self.whistleCheckpointIntervalSeconds = max(1, whistleCheckpointIntervalSeconds)
        self.onCheckpointSaved = onCheckpointSaved
        self.onLiveWords = onLiveWords
        self.onPressureStateChanged = onPressureStateChanged
        self.onBeginAudioWork = onBeginAudioWork
        self.onEndAudioWork = onEndAudioWork
    }

    public func start(noteID: UUID, captureURL: URL) {
        // A foreground job is temporary. Keep the request parked without
        // loading a model or opening the capture until that job is done.
        guard mode().allowsPrecomputeDuringRecording else { return }
        // Physical RAM below the 3 GB class floor cannot recover during a recording.
        guard pressure.physicalMemory() >= PrecomputePressure.minimumPhysicalMemoryBytes else { return }

        let cancel = CancelFlag()
        let result: (previous: (Task<Void, Never>?, CancelFlag?), alreadyRunning: Bool) = state.withLock { s in
            if s.noteID == noteID, s.task != nil, s.cancelFlag?.isSet == false { return ((nil, nil), true) }
            s.cancelFlag?.set()
            let old = (s.task, s.cancelFlag)
            s.generation &+= 1
            let generation = s.generation
            s.noteID = noteID
            s.cancelFlag = cancel
            s.finishingRecording = false
            s.task = Task.detached(priority: .utility) { [weak self] in
                old.1?.set()
                old.0?.cancel()
                await old.0?.value
                await self?.followLoop(noteID: noteID, captureURL: captureURL, generation: generation, cancel: cancel)
            }
            return (old, false)
        }
        if result.alreadyRunning {
            wakeSignal.signal()
            return
        }
        result.previous.1?.set()
        wakeSignal.signal()
        result.previous.0?.cancel()
    }

    public func stop(noteID: UUID) async {
        await cancelCurrent(noteID: noteID)?.value
    }

    public func suspend() {
        _ = cancelCurrent()
    }

    public func preempt() async {
        await cancelCurrent()?.value
    }

    // Stop, a saved job and model deletion may overlap. All must join the
    // same worker until its last native call ends. Only followLoop clears it.
    func cancelCurrent(noteID: UUID? = nil) -> Task<Void, Never>? {
        let running = state.withLock { s -> Task<Void, Never>? in
            if let noteID, s.noteID != noteID { return nil }
            // Only Stop joins the recording for its own note. A suspension or preemption
            // takes precedence, whether it arrives before or after Stop.
            if noteID == nil {
                s.finishingRecording = false
            } else if s.cancelFlag?.isSet == false {
                s.finishingRecording = true
            }
            s.cancelFlag?.set()
            return s.task
        }
        guard let running else { return nil }
        wakeSignal.signal()
        running.cancel()
        return running
    }

    /// Signals a paused follower loop to re-check thermal, Low Power Mode, and memory headroom immediately.
    public func wake() {
        wakeSignal.signal()
    }

    public func hasPrecomputeCheckpoint(for noteID: UUID) -> Bool {
        // Transcoding to AAC changes the PCM. Preserve the CAF for exact matching even though there is
        // no resumable cursor. This existence check never authorizes reuse of an individual span.
        let recognizer: SpeechRecognizer
        switch engine() {
        case .none: return false
        case .cohere:
            let hasCache = checkpoints.cohereCacheURL(for: noteID).map(CohereDiskRawCache.hasData(at:)) ?? false
            let hasCursor = checkpoints.cohereCursorURL(for: noteID).map(CohereCursorCheckpoint.hasData(at:)) ?? false
            return hasCache || hasCursor
        case .parakeet: recognizer = .parakeet
        case .whistle: recognizer = .whistle
        }
        guard let loaded = try? checkpoints.load(noteID) else { return false }
        return loaded.isPrecompute && loaded.committedPrefix != nil &&
            loaded.model == recognizer.checkpointModel(language: "")
    }

    private func recordedSpeakersURL(for noteID: UUID) -> URL? {
        checkpoints.cohereCacheURL(for: noteID)?.deletingLastPathComponent()
            .appendingPathComponent(RecordedSpeakers.filename)
    }

    public func discardPrecomputedSpans(for noteID: UUID) {
        if let url = recordedSpeakersURL(for: noteID) { try? FileManager.default.removeItem(at: url) }
        if let url = checkpoints.cohereCacheURL(for: noteID) { try? FileManager.default.removeItem(at: url) }
        if let url = checkpoints.cohereCursorURL(for: noteID) { try? FileManager.default.removeItem(at: url) }
        if let url = checkpoints.cohereSpansURL(for: noteID) { try? FileManager.default.removeItem(at: url) }
    }

    /// Runs a single synchronous-to-current-disk pass over committed frames in `captureURL`, writing
    /// prefix-verified `work/checkpoint.json` (+ `work/clips.pcm` for Parakeet with speakers).
    /// Useful both inside `followLoop` and for deterministic event-gated tests with zero wall-clock sleeps.
    public func runOnce(noteID: UUID, captureURL: URL) async {
        let policy = TranscriptionModePolicy.evaluate(
            rawMode: mode().rawValue,
            hasForegroundSavedJob: pressure.hasForegroundSavedJob(),
            manualTranscribeRequested: false,
            platformSupportsPrecompute: true
        )
        guard policy.spawnWorkerDuringRecording, !pressure.shouldYield() else { return }
        let cancel = CancelFlag()
        await withTaskCancellationHandler {
            _ = await runPass(noteID: noteID, captureURL: captureURL, cancel: cancel, continuous: false)
        } onCancel: { cancel.set() }
    }

    // MARK: - Follower loop

    private func isCurrent(generation: UInt64) -> Bool {
        state.withLock { $0.generation == generation }
    }

    private func followLoop(noteID: UUID, captureURL: URL, generation: UInt64, cancel: CancelFlag) async {
        var pausedReason: PrecomputePressure.YieldReason?
        defer {
            if pausedReason != nil {
                onPressureStateChanged?(noteID, nil)
            }
            state.withLock { s in
                if s.generation == generation, s.noteID == noteID, s.cancelFlag === cancel {
                    s.noteID = nil
                    s.task = nil
                    s.cancelFlag = nil
                }
            }
        }

        while !cancel.isSet && !Task.isCancelled && isCurrent(generation: generation) {
            let epoch = wakeSignal.currentEpoch()
            guard mode().allowsPrecomputeDuringRecording else { break }
            if pressure.hasForegroundSavedJob() {
                if pausedReason != .foregroundJob {
                    pausedReason = .foregroundJob
                    onPressureStateChanged?(noteID, .foregroundJob)
                }
                await wakeSignal.wait(since: epoch, timeout: pollInterval, cancel: cancel)
                continue
            }

            let chosen = engine()
            guard case .none = chosen else {
                if let reason = loadPressure(for: chosen) {
                    if pausedReason != reason {
                        pausedReason = reason
                        onPressureStateChanged?(noteID, reason)
                    }
                    if reason == .physicalMemoryFloor || reason == .cancelled {
                        break
                    }
                    await wakeSignal.wait(since: epoch, timeout: pollInterval, cancel: cancel)
                    continue
                }
                if pausedReason != nil {
                    pausedReason = nil
                    onPressureStateChanged?(noteID, nil)
                }
                let passResult = await runPass(
                    noteID: noteID,
                    captureURL: captureURL,
                    chosen: chosen,
                    cancel: cancel,
                    continuous: true
                )
                guard !cancel.isSet && !Task.isCancelled && isCurrent(generation: generation) else { break }
                switch passResult {
                case .unusableEngine:
                    break
                case .yielded(let reason):
                    if pausedReason != reason {
                        pausedReason = reason
                        onPressureStateChanged?(noteID, reason)
                    }
                    if reason == .physicalMemoryFloor || reason == .cancelled {
                        return
                    }
                    let waitEpoch = wakeSignal.currentEpoch()
                    // Re-check before waiting so a wakeup that arrived during pass teardown is never missed.
                    if loadPressure(for: chosen) != nil {
                        await wakeSignal.wait(since: waitEpoch, timeout: pollInterval, cancel: cancel)
                    }
                case .busyOrStopped:
                    await wakeSignal.wait(since: epoch, timeout: pollInterval, cancel: cancel)
                }
                if case .unusableEngine = passResult { break }
                continue
            }
            break
        }
    }

    private enum PassOutcome {
        case unusableEngine
        case yielded(PrecomputePressure.YieldReason)
        case busyOrStopped
    }

    private func loadPressure(for choice: EngineChoice) -> PrecomputePressure.YieldReason? {
        switch choice {
        case .parakeet:
            return pressure.yieldReason(minMemoryBytes: ParakeetMemory.beforeLoadBytes,
                                        minPhysicalMemoryBytes: SpeechCapability.minimumPhysicalMemory)
        case .whistle:
            return pressure.yieldReason(minMemoryBytes: Int64(WhistleCapability.loadHeadroom))
        case .cohere:
            return coherePressure(loaded: false)
        case .none:
            return pressure.yieldReason()
        }
    }

    /// On the recording thread, after a native call that was already running when Stop arrived.
    /// Only add to an existing cache. Creating the first entry could change which audio file is kept.
    private func keepPhraseAtStop(noteID: UUID, cancel: CancelFlag) -> Bool {
        guard cancel.isSet, mode().allowsPrecomputeDuringRecording, coherePressure(loaded: true) == nil,
              let url = checkpoints.cohereCacheURL(for: noteID), CohereDiskRawCache.hasData(at: url) else { return false }
        return state.withLock { $0.noteID == noteID && $0.cancelFlag === cancel && $0.finishingRecording }
    }

    private func coherePressure(loaded: Bool) -> PrecomputePressure.YieldReason? {
        if pressure.isMemoryWarningActive() { return .lowMemoryHeadroom }
        return pressure.yieldReason(minMemoryBytes: loaded ? CohereMemory.beforeWindowBytes : CohereMemory.beforeLoadBytes,
                                    minPhysicalMemoryBytes: SpeechCapability.cohereMinimumPhysicalMemory)
    }

    /// Why the speakers may not be heard now: the rule of `allowsLiveDiarization`, and before the diarizer loads also
    /// room for the diarizer itself and Cohere's next window, so that it is not released again after one window.
    private func speakerPressure(open: Bool, besideWords: Bool = false) -> PrecomputePressure.YieldReason? {
        if pressure.isMemoryWarningActive() { return .lowMemoryHeadroom }
        return pressure.yieldReason(
            minMemoryBytes: SpeakerMemory.beforeDiarizerBytes
                + (open ? 0 : SpeakerMemory.diarizerBytes)
                + (open && !besideWords ? 0 : CohereMemory.beforeWindowBytes),
            minPhysicalMemoryBytes: SpeechCapability.minimumPhysicalMemory
        )
    }

    @discardableResult
    private func runPass(
        noteID: UUID,
        captureURL: URL,
        chosen: EngineChoice? = nil,
        cancel: CancelFlag,
        continuous: Bool
    ) async -> PassOutcome {
        let chosen = chosen ?? engine()
        switch chosen {
        case .none:
            return .unusableEngine
        case .cohere(let transcriber):
            guard SpeechCapability.cohereCapable(physicalMemory: pressure.physicalMemory()),
                  transcriber.recordingAssetsReady else { return .unusableEngine }
            if let reason = coherePressure(loaded: false) { return .yielded(reason) }
            guard budget.tryAcquire() else { return .busyOrStopped }
            defer { budget.release() }
            await onBeginAudioWork?()
            let result = await followCohere(noteID: noteID, captureURL: captureURL, transcriber: transcriber,
                                            cancel: cancel, continuous: continuous)
            await onEndAudioWork?()
            return result
        case .parakeet(let config):
            guard config.models.speechReady, ParakeetFiles(root: config.models.root).present() else { return .unusableEngine }
            if let reason = pressure.yieldReason(
                minMemoryBytes: ParakeetMemory.beforeLoadBytes,
                minPhysicalMemoryBytes: SpeechCapability.minimumPhysicalMemory
            ) {
                return .yielded(reason)
            }
            guard budget.tryAcquire() else { return .busyOrStopped }
            defer { budget.release() }
            await onBeginAudioWork?()
            if !cancel.isSet && !Task.isCancelled {
                await followParakeet(noteID: noteID, captureURL: captureURL, config: config, cancel: cancel, continuous: continuous)
            }
            await onEndAudioWork?()
            if let reason = pressure.yieldReason(
                minMemoryBytes: ParakeetMemory.beforeWindowBytes,
                minPhysicalMemoryBytes: SpeechCapability.minimumPhysicalMemory
            ) {
                return .yielded(reason)
            }
            return .busyOrStopped
        case .whistle(let config):
            var cap = config.acceptance()
            cap.bundleVerified = config.skipBundleVerification ? true : await WhistleRuntime.verifyBundle(config.bundle)
            guard cap.available else { return .unusableEngine }
            if let reason = pressure.yieldReason(
                minMemoryBytes: Int64(WhistleCapability.loadHeadroom),
                minPhysicalMemoryBytes: PrecomputePressure.minimumPhysicalMemoryBytes
            ) {
                return .yielded(reason)
            }
            guard budget.tryAcquire() else { return .busyOrStopped }
            defer { budget.release() }
            await onBeginAudioWork?()
            if !cancel.isSet && !Task.isCancelled {
                await followWhistle(noteID: noteID, captureURL: captureURL, config: config, capability: cap, cancel: cancel, continuous: continuous)
            }
            await onEndAudioWork?()
            if let reason = pressure.yieldReason(
                minMemoryBytes: Int64(WhistleCapability.windowHeadroom),
                minPhysicalMemoryBytes: PrecomputePressure.minimumPhysicalMemoryBytes
            ) {
                return .yielded(reason)
            }
            return .busyOrStopped
        }
    }

    // MARK: - Cohere

    private struct CohereYield: Error {
        let reason: PrecomputePressure.YieldReason
    }

    /// Computes the next Cohere read frame count from `cursor` up to `safe` at sample rate `rate`.
    /// Always accepts any positive read that completes a whole-second boundary (even when `< 0.1 s` remains
    /// before that boundary), and otherwise waits for at least 0.1 s of new audio to avoid tiny polls.
    static func cohereReadCount(cursor: UInt64, safe: UInt64, rate: Int) -> UInt64 {
        guard safe > cursor, rate > 0 else { return 0 }
        let stride = UInt64(rate)
        let minimum = stride / 10
        let remainder = cursor % stride
        let toBoundary = remainder == 0 ? stride : (stride - remainder)
        let available = safe - cursor
        if available >= toBoundary {
            return toBoundary
        }
        return available >= minimum ? available : 0
    }

    /// A partial read needs 100 ms of audio. Round up to that interval and give the capture
    /// writer another 10 ms. Use each estimate just once in case the writer stops advancing.
    static func nextCohereWait(remaining: inout Int?, pollInterval: Duration) -> Duration {
        guard let samples = remaining else { return pollInterval }
        remaining = nil
        let tenths = max(1, (samples + 1_599) / 1_600)
        return min(pollInterval, .milliseconds(tenths * 100 + 10))
    }

    private func followCohere(noteID: UUID, captureURL: URL, transcriber: CohereTranscriber,
                              cancel: CancelFlag, continuous: Bool) async -> PassOutcome {
        let worker = CohereRecordingWorker()
        var samplesUntilClose: Int?
        var onGPU = false
        var source: LiveCAFReader?
        defer { source?.close() }
        var cursor: UInt64 = 0
        var lastSavedFrame: UInt64 = 0
        var lastSafeThrough: UInt64 = 0
        var prefixHasher = LiveCAFReader.IncrementalPrefixHasher()
        var attemptedRestore = false
        var lastConsistent: CohereRecordingSession.Snapshot?
        var words: [DraftWord] = []
        var draftBytes = 0
        var publishedCount = 0
        var loaded = false
        var speakers: RecordingSpeakerFollower?
        var askForSpeakersAt: UInt64 = 0
        let cursorURL = checkpoints.cohereCursorURL(for: noteID) ?? CohereCursorCheckpoint.defaultURL(forAudioURL: captureURL)
        let spansURL = checkpoints.cohereSpansURL(for: noteID) ?? CohereClosedSpanLog.defaultURL(forAudioURL: captureURL)
        var spanLog: CohereClosedSpanLog?
        let check: @Sendable (Bool) throws -> Void = { [self] loaded in
            guard !cancel.isSet, mode().allowsPrecomputeDuringRecording else { throw CancellationError() }
            if let reason = coherePressure(loaded: loaded) { throw CohereYield(reason: reason) }
        }
        var result = PassOutcome.busyOrStopped
        do {
            while !Task.isCancelled {
                let epoch = wakeSignal.currentEpoch()
                if let follower = speakers, follower.isOpen, speakerPressure(open: true) == .lowMemoryHeadroom {
                    // Little memory is left: the speakers give theirs back before the words have to stop for it. A
                    // memory warning stops the words as well, as it does without the speakers.
                    speakersLeftForStop.withLock { $0 = noteID }
                    speakers = nil
                    await follower.close()
                }
                try check(loaded)
                if source == nil { source = try? LiveCAFReader(url: captureURL) }
                if let reader = source {
                    let rate = reader.sampleRate
                    guard rate == 48_000 || rate == 16_000 else { throw TranscriptionError.failed(.audio) }
                    if !attemptedRestore {
                        attemptedRestore = true
                        let validated: CohereCursorCheckpoint.ValidatedResume?
                        do {
                            validated = try CohereCursorCheckpoint.validateResume(
                                cursorURL: cursorURL,
                                spansURL: spansURL,
                                audioURL: captureURL,
                                cafReader: reader,
                                rawCache: transcriber.rawCache(forAudioURL: captureURL),
                                preferMetal: transcriber.preferMetal,
                                makeVADHandle: { try transcriber.makeRecordingVADHandle(cancel: cancel) },
                                isCancelled: { cancel.isSet || self.coherePressure(loaded: false) != nil }
                            )
                        } catch is CancellationError {
                            try check(loaded)
                            validated = nil
                        } catch {
                            validated = nil
                        }
                        if let validated {
                            let existing = validated.cursor
                            let replayOutcome: (canResume: Bool, words: [DraftWord], bytes: Int) = {
                                guard !validated.closedSpans.isEmpty else { return (true, [], 0) }
                                var replayed: [DraftWord] = []
                                var replayedBytes = 0
                                for (closed, raw) in zip(validated.closedSpans, validated.cachedEntries) {
                                    let span = CohereFinal.Span(startSample: closed.startSample, endSample: closed.endSample, reason: closed.reason)
                                    let placed = CohereFinal.placeWords(raw: raw, segment: span, sampleCount: closed.endSample - closed.startSample)
                                    let draft = placed.map { DraftWord(speaker: "", startMs: $0.startMs, endMs: $0.endMs, text: $0.text) }
                                    replayedBytes += draft.reduce(0) { $0 + 96 + $1.text.utf8.count }
                                    guard replayedBytes <= CohereDiskRawCache.maximumBytes else {
                                        return (false, [], 0)
                                    }
                                    replayed.append(contentsOf: draft)
                                }
                                return (true, replayed, replayedBytes)
                            }()
                            let vadHandle = validated.vadHandle
                            if replayOutcome.canResume,
                               (try? await worker.prime(start: {
                                   try transcriber.recordingSession(
                                       url: captureURL,
                                       rate: rate,
                                       cancel: cancel,
                                       restored: existing,
                                       vadHandle: vadHandle
                                   )
                               })) != nil {
                                prefixHasher = validated.prefixHasher
                                cursor = UInt64(existing.sourceFrame)
                                lastSavedFrame = cursor
                                spanLog = CohereClosedSpanLog(
                                    fileURL: spansURL,
                                    initialCount: existing.closedSpanCount,
                                    initialByteLength: existing.closedSpansByteLength
                                )
                                if !replayOutcome.words.isEmpty, onLiveWords != nil {
                                    words = replayOutcome.words
                                    draftBytes = replayOutcome.bytes
                                    onLiveWords?(noteID, words, .cohereNano)
                                    publishedCount = words.count
                                }
                            }
                        }
                        if spanLog == nil {
                            spanLog = CohereClosedSpanLog(fileURL: spansURL)
                        }
                    }
                    let safe = try reader.safeThroughFrame(safetyMarginFrames: safetyMarginFrames)
                    lastSafeThrough = max(lastSafeThrough, safe)
                    guard safe >= cursor else { throw LiveCAFReader.Error.shortRead }
                    // A phrase can close between whole seconds. Align reads to whole-second boundaries whenever
                    // `safe` crosses one (accepting any positive read that completes the boundary so partial
                    // tails like 0.95 s never stall), while taking >= 0.1 s partial tails for low live-caption latency.
                    let minimum = UInt64(rate) / 10
                    let count = Self.cohereReadCount(cursor: cursor, safe: safe, rate: rate)
                    if count > 0 {
                        let block = try reader.readFloats(fromFrame: cursor, frameCount: count)
                        let nextCursor = cursor + count
                        let atSecondBoundary = nextCursor.isMultiple(of: UInt64(rate))
                        let step = try await worker.consume(block, captureSnapshot: atSecondBoundary, start: {
                            try transcriber.recordingSession(url: captureURL, rate: rate, cancel: cancel, restored: nil)
                        }, keepPhraseAtStop: { [self] in
                            keepPhraseAtStop(noteID: noteID, cancel: cancel)
                        }, check: check)
                        loaded = step.loaded
                        onGPU = step.onGPU
                        samplesUntilClose = step.samplesUntilPossibleClose
                        try check(loaded)
                        cursor = nextCursor
                        if !step.closedSpans.isEmpty {
                            _ = spanLog?.append(step.closedSpans)
                        }
                        if let snap = step.snapshot, atSecondBoundary {
                            lastConsistent = snap
                            let checkpointIntervalFrames = UInt64(rate) * whistleCheckpointIntervalSeconds
                            if cursor - lastSavedFrame >= checkpointIntervalFrames, let spanLog {
                                if persistCohereCursor(
                                    snapshot: snap,
                                    spanLog: spanLog,
                                    captureURL: captureURL,
                                    cursorURL: cursorURL,
                                    reader: reader,
                                    sourceRate: rate,
                                    safeThrough: safe,
                                    prefixHasher: &prefixHasher,
                                    cancel: cancel,
                                    allowWhenCancelled: false
                                ) {
                                    lastSavedFrame = UInt64(snap.inputFrames)
                                }
                            }
                        }
                        if !step.words.isEmpty, onLiveWords != nil {
                            draftBytes += step.words.reduce(0) { $0 + 96 + $1.text.utf8.count }
                            guard draftBytes <= CohereDiskRawCache.maximumBytes else { throw CancellationError() }
                            words.append(contentsOf: step.words)
                        }
                        // After resuming a long recording, replay cached words as one snapshot. Rebuilding
                        // the entire board for every old phrase makes catch-up quadratic.
                        if words.count > publishedCount, step.decoded || safe - cursor < minimum {
                            onLiveWords?(noteID, words, .cohereNano)
                            publishedCount = words.count
                        }
                        continue
                    }
                    // The words have caught up. Offer the speakers one window, with the word model already loaded.
                    // It is asked again after every 30 s of audio: the diarizer may have been installed since, or
                    // Identify speakers turned off.
                    if loaded, recordingSpeakers != nil, cursor >= askForSpeakersAt,
                       speakersLeftForStop.withLock({ $0 }) != noteID,
                       speakers != nil || speakerPressure(open: false) == nil {
                        askForSpeakersAt = cursor + 30 * UInt64(rate)
                        let engines = await recordingSpeakers?()
                        if engines == nil {
                            await speakers?.close()
                            speakers = nil
                        } else if let engines, speakers == nil {
                            speakers = RecordingSpeakerFollower(
                                engines: engines,
                                fileURL: recordedSpeakersURL(for: noteID) ?? RecordedSpeakers.defaultURL(forAudioURL: captureURL),
                                sampleRate: rate
                            )
                        }
                    }
                    if let follower = speakers {
                        // Only let new words run beside a window with room for both and the GPU actually in use.
                        let beside = continuous && onGPU && SpeakersBesideWords.deviceAllows()
                            && speakerPressure(open: true, besideWords: true) == nil
                        let step = await follower.step(reader, through: safe, cancel: cancel,
                                                       wake: beside ? wakeSignal : nil) { [self] open in
                            speakerPressure(open: open, besideWords: beside) == nil
                        }
                        switch step {
                        case .advanced: continue
                        case .waiting: break
                        case .failed:
                            speakersLeftForStop.withLock { $0 = noteID }
                            speakers = nil
                            continue
                        }
                    }
                }
                guard continuous else { break }
                let wait = Self.nextCohereWait(remaining: &samplesUntilClose, pollInterval: pollInterval)
                await wakeSignal.wait(since: epoch, timeout: wait, cancel: cancel)
            }
        } catch let pause as CohereYield {
            if pause.reason == .lowMemoryHeadroom, speakers?.isOpen == true {
                speakersLeftForStop.withLock { $0 = noteID }
            }
            result = .yielded(pause.reason)
        } catch {
            // A broken read, model or decode ends optional work. Stop re-plans every span from the saved audio.
            result = .unusableEngine
        }
        if let reader = source, let snap = lastConsistent, let spanLog,
           UInt64(snap.inputFrames) > lastSavedFrame, lastSafeThrough > 0 {
            let flushSafe = (try? reader.safeThroughFrame(safetyMarginFrames: safetyMarginFrames)) ?? lastSafeThrough
            _ = persistCohereCursor(
                snapshot: snap,
                spanLog: spanLog,
                captureURL: captureURL,
                cursorURL: cursorURL,
                reader: reader,
                sourceRate: reader.sampleRate,
                safeThrough: max(lastSafeThrough, flushSafe),
                prefixHasher: &prefixHasher,
                cancel: cancel,
                allowWhenCancelled: true
            )
        }
        await speakers?.close()
        await worker.close()
        return result
    }

    @discardableResult
    private func persistCohereCursor(
        snapshot: CohereRecordingSession.Snapshot,
        spanLog: CohereClosedSpanLog,
        captureURL: URL,
        cursorURL: URL,
        reader: LiveCAFReader,
        sourceRate: Int,
        safeThrough: UInt64,
        prefixHasher: inout LiveCAFReader.IncrementalPrefixHasher,
        cancel: CancelFlag,
        allowWhenCancelled: Bool
    ) -> Bool {
        let framesRead = UInt64(snapshot.inputFrames)
        guard framesRead > 0, framesRead.isMultiple(of: UInt64(sourceRate)),
              let spansByteLength = spanLog.byteLength(forCount: snapshot.closedSpanCount) else { return false }
        let lookahead = sourceRate == 48_000 ? Int(LiveCAFReader.firLookaheadFrames) : 0
        let minRequired = CommittedPrefix.minRequiredCafSourceFrames(
            consumed16kSamples: UInt64(max(0, snapshot.processedSamples)),
            sourceSampleRateHz: sourceRate,
            resamplerLookaheadFrames: lookahead
        )
        let committedFrames = max(framesRead, minRequired)
        guard committedFrames <= safeThrough else { return false }
        let sha: String
        do {
            sha = try prefixHasher.advance(
                to: committedFrames,
                using: reader,
                checkTaskCancellation: !allowWhenCancelled
            ) {
                allowWhenCancelled ? false : (cancel.isSet || self.coherePressure(loaded: true) != nil)
            }
        } catch {
            return false
        }
        let checkpoint = CohereCursorCheckpoint(
            version: CohereCursorCheckpoint.currentVersion,
            source: captureURL.lastPathComponent,
            sourceSampleRateHz: sourceRate,
            sourceFrame: Int64(framesRead),
            committedFrames: committedFrames,
            prefixSha256: sha,
            vadModelIdentity: snapshot.vadModelIdentity,
            processedSamples: snapshot.processedSamples,
            gate: snapshot.gate,
            fir: snapshot.fir,
            vad: snapshot.vad,
            retainedBase: snapshot.retainedBase,
            retainedPCM: snapshot.retainedPCM,
            closedSpanCount: snapshot.closedSpanCount,
            closedSpansByteLength: spansByteLength
        )
        return (try? checkpoint.save(to: cursorURL)) != nil
    }

    // MARK: - Parakeet + Streaming Sortformer

    private func followParakeet(
        noteID: UUID,
        captureURL: URL,
        config: ParakeetEngine,
        cancel: CancelFlag,
        continuous: Bool
    ) async {
        // Wait for the CAF header to appear on disk (only in continuous mode).
        var reader: LiveCAFReader?
        while reader == nil {
            let epoch = wakeSignal.currentEpoch()
            if cancel.isSet || pressure.shouldYield(
                minMemoryBytes: ParakeetMemory.beforeLoadBytes,
                minPhysicalMemoryBytes: SpeechCapability.minimumPhysicalMemory
            ) { return }
            if let opened = try? LiveCAFReader(url: captureURL) {
                reader = opened
            } else if continuous {
                await wakeSignal.wait(since: epoch, timeout: pollInterval, cancel: cancel)
            } else {
                return
            }
        }
        guard let reader else { return }
        defer { reader.close() }

        let detector: URL?
        do {
            detector = try config.models.checked(cancel: cancel)
        } catch {
            return
        }

        let sourceRate = reader.sampleRate
        let blockFrames = UInt64(AppleSpeechWindows.samples(AppleSpeechWindows.blockMs, sampleRate: sourceRate))
        let lookahead = sourceRate == 48_000 ? Int(LiveCAFReader.firLookaheadFrames) : 0
        guard let sourceFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sourceRate), channels: 1, interleaved: false),
              let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(Limits.asrRate), channels: 1, interleaved: false) else {
            return
        }
        let converter: AVAudioConverter? = sourceFormat == outputFormat ? nil : AVAudioConverter(from: sourceFormat, to: outputFormat)
        converter?.downmix = true

        // Attempt to resume from a verified precompute checkpoint (e.g. after thermal/Low Power Mode pause).
        var prefixHasher = LiveCAFReader.IncrementalPrefixHasher()
        var resumedCheckpoint: CheckpointState?
        if let loaded = (try? checkpoints.load(noteID)) ?? nil,
           loaded.isPrecompute,
           loaded.source == captureURL.lastPathComponent,
           loaded.model == SpeechRecognizer.parakeet.checkpointModel(language: ""),
           let recognition = loaded.recognition,
           recognition.position > 0,
           let prefix = loaded.committedPrefix,
           prefix.kind == .cafPcm16LeFrames,
           prefix.sourceSampleRateHz == sourceRate {
            var verifyHasher = LiveCAFReader.IncrementalPrefixHasher()
            let verifiedSha: String?
            do {
                verifiedSha = try verifyHasher.advance(to: prefix.committedUnitCount, using: reader, isCancelled: {
                    cancel.isSet || pressure.shouldYield(
                        minMemoryBytes: ParakeetMemory.beforeLoadBytes,
                        minPhysicalMemoryBytes: SpeechCapability.minimumPhysicalMemory
                    )
                })
            } catch is CancellationError {
                // Yield/cancel interrupted verification: return immediately without touching checkpoint or clips.pcm.
                return
            } catch {
                verifiedSha = nil
            }
            if verifiedSha == prefix.prefixSha256 {
                // Validate speaker clip sidecar availability before accepting restoration so we never restore
                // a checkpoint whose referenced voice clips are missing or truncated.
                let clipsValid: Bool
                if let speakerCP = loaded.speakers, speakerCP.clipSamples > 0 {
                    if let url = checkpoints.clipsURL(for: noteID),
                       let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize),
                       size >= 0,
                       UInt64(size) >= UInt64(speakerCP.clipSamples) * 4 {
                        clipsValid = true
                    } else {
                        clipsValid = false
                    }
                } else {
                    clipsValid = true
                }
                if clipsValid {
                    prefixHasher = verifyHasher
                    resumedCheckpoint = loaded
                }
            }
        }

        // Optional streaming Sortformer + clips.pcm (matching TranscriptionJob's streaming speaker plan).
        // When resuming an ASR checkpoint whose speakers were absent or shed (`speakers == nil` or `failed`),
        // keep `windowSpeakers = nil` so subsequent checkpoints preserve `speakers: nil` and Stop deterministically
        // runs whole-file batch diarization instead of reusing a tail-only diarizer state.
        let canStreamSpeakers = resumedCheckpoint == nil
            || (resumedCheckpoint?.speakers != nil && resumedCheckpoint?.speakers?.failed == false)
        var windowSpeakers: WindowSpeakers?
        if canStreamSpeakers, config.identifySpeakers(), let engines = await config.speakerEngines?() {
            let printsReady = await config.printsReady()
            if cancel.isSet || pressure.shouldYield(
                minMemoryBytes: ParakeetMemory.beforeLoadBytes,
                minPhysicalMemoryBytes: SpeechCapability.minimumPhysicalMemory
            ) {
                return
            }
            let keepingClips = resumedCheckpoint?.speakers?.clipSamples
            let clips: ClipFile?
            if printsReady, let url = checkpoints.clipsURL(for: noteID) {
                if let opened = try? ClipFile(url: url, keeping: keepingClips) {
                    clips = opened
                } else if keepingClips != nil {
                    // Clip restoration failed despite validation; drop restoration rather than running without clips.
                    resumedCheckpoint = nil
                    prefixHasher = LiveCAFReader.IncrementalPrefixHasher()
                    clips = try? ClipFile(url: url, keeping: nil)
                } else {
                    clips = nil
                }
            } else {
                clips = nil
            }
            let liveMatching: LiveMatching?
            if printsReady, clips != nil, let drafts = config.drafts {
                liveMatching = LiveMatching(
                    noteID: noteID,
                    drafts: drafts,
                    voices: config.liveVoices ?? { [] },
                    autoName: config.automaticallyNameVoices
                )
            } else {
                liveMatching = nil
            }
            windowSpeakers = try? WindowSpeakers(
                engines: engines,
                clips: clips,
                restored: resumedCheckpoint?.speakers,
                availableMemory: pressure.availableMemory,
                live: liveMatching,
                canMatchLive: { [pressure] in !cancel.isSet && pressure.allowsLiveVoiceprints() }
            )
        }
        defer { windowSpeakers?.close() }

        let speech: (any SpeechDetecting)? = detector.flatMap { try? config.runtime.makeDetector(SileroConfig(model: $0)) }
        let files = ParakeetFiles(root: config.models.root)

        var decoder: SpeechWordDecoder?
        let input: SpeechInput? = speech != nil ? SpeechInput(start: resumedCheckpoint?.recognition?.start ?? 0) : nil
        var inferenceNanoseconds: UInt64 = 0
        let startedAt = TranscriptionJob.uptimeMs()

        let recognize: (PcmAudio, Int64) throws -> Transcript = { [pressure, runtime = config.runtime] audio, startMs in
            if cancel.isSet || pressure.shouldYield(
                minMemoryBytes: decoder == nil ? ParakeetMemory.beforeLoadBytes : ParakeetMemory.beforeWindowBytes,
                minPhysicalMemoryBytes: SpeechCapability.minimumPhysicalMemory
            ) {
                throw CancellationError()
            }
            if decoder == nil {
                decoder = SpeechWordDecoder(try runtime.makeDecoder(ParakeetConfig(files)), cancelled: { cancel.isSet })
            }
            let began = DispatchTime.now().uptimeNanoseconds
            let start = startMs * Int64(Limits.asrRate) / 1000
            let detectorInput = speech.map { _ in Self.detectorInput(input, from: start, audio) }
            let decoded = try ParakeetDecode.transcribe(
                audio,
                decoder: decoder!,
                detector: speech,
                detectorInput: detectorInput,
                policy: .wholeSpans,
                cutting: DecodeCutting.cutting(detectorReady: speech != nil)
            )
            inferenceNanoseconds += DispatchTime.now().uptimeNanoseconds - began
            input?.discard(before: start + Int64(audio.samples.count - IncrementalTranscript.overlapSamples))
            let words = Transcript(decoded.words.map { Word("", $0.startMs, $0.endMs, $0.text) })
            if cancel.isSet || pressure.shouldYield(minPhysicalMemoryBytes: SpeechCapability.minimumPhysicalMemory) {
                throw CancellationError()
            }
            return try windowSpeakers?.window(audio, startMs: startMs, words: words) {
                if cancel.isSet || !pressure.allowsLiveVoiceprints() { throw CancellationError() }
            } ?? words
        }

        var transcript: IncrementalTranscript?
        var framesRead: UInt64 = 0
        var reportedMs: Int64 = 0

        if let resumed = resumedCheckpoint, let recognition = resumed.recognition {
            // Fast-forward converted audio up to `recognition.position` without invoking `recognize`, keeping only
            // `[recognition.start ..< recognition.position)` for the restored incremental window.
            var convertedPosition: Int64 = 0
            var window: [Float] = []
            var trailing: [Float] = []
            guard let safeThrough = try? reader.safeThroughFrame(safetyMarginFrames: safetyMarginFrames) else { return }
            while convertedPosition < recognition.position && framesRead + blockFrames <= safeThrough {
                if cancel.isSet || pressure.shouldYield(
                    minMemoryBytes: ParakeetMemory.beforeLoadBytes,
                    minPhysicalMemoryBytes: SpeechCapability.minimumPhysicalMemory
                ) { return }
                guard let floats = try? reader.readFloats(fromFrame: framesRead, frameCount: blockFrames) else { return }
                let samples16k: [Float]
                if let converter {
                    guard let converted = Self.convertBlock(floats, sourceFormat: sourceFormat, outputFormat: outputFormat, converter: converter) else { return }
                    samples16k = converted
                } else {
                    samples16k = floats
                }
                framesRead += blockFrames
                let need = Int(min(Int64(samples16k.count), recognition.position - convertedPosition))
                let windowStart = Int(max(0, recognition.start - convertedPosition))
                if windowStart < need {
                    window.append(contentsOf: samples16k[windowStart..<need])
                }
                convertedPosition += Int64(need)
                if convertedPosition == recognition.position, need < samples16k.count {
                    trailing = Array(samples16k[need...])
                }
            }
            if convertedPosition == recognition.position,
               let restoredTranscript = try? IncrementalTranscript(
                   restored: recognition.state(
                       window: window,
                       words: resumed.draftWords.map { Word($0.speaker, $0.startMs, $0.endMs, $0.text) }
                   ),
                   recognize: recognize
               ) {
                input?.append(window)
                transcript = restoredTranscript
                reportedMs = recognition.doneMs
                let restoredWords = resumed.draftWords
                if !restoredWords.isEmpty {
                    config.drafts?.mutate(noteID) { $0.observingWords(restoredWords) }
                    onLiveWords?(noteID, restoredWords, .parakeet)
                }
                if !trailing.isEmpty {
                    input?.append(trailing)
                    do {
                        try restoredTranscript.accept(trailing, count: trailing.count)
                    } catch {
                        return
                    }
                }
            } else {
                // Could not fast-forward cleanly; restart from frame 0.
                framesRead = 0
                prefixHasher = LiveCAFReader.IncrementalPrefixHasher()
                converter?.reset()
                windowSpeakers?.close()
                windowSpeakers = nil
                transcript = try? IncrementalTranscript(recognize: recognize)
            }
        } else {
            transcript = try? IncrementalTranscript(recognize: recognize)
        }

        guard let transcript else { return }

        while !cancel.isSet && !pressure.shouldYield(
            minMemoryBytes: decoder == nil ? ParakeetMemory.beforeLoadBytes : ParakeetMemory.beforeWindowBytes,
            minPhysicalMemoryBytes: SpeechCapability.minimumPhysicalMemory
        ) {
            let epoch = wakeSignal.currentEpoch()
            guard let safeThrough = try? reader.safeThroughFrame(safetyMarginFrames: safetyMarginFrames) else { return }
            if framesRead + blockFrames <= safeThrough {
                guard let floats = try? reader.readFloats(fromFrame: framesRead, frameCount: blockFrames) else { return }
                let samples16k: [Float]
                if let converter {
                    guard let converted = Self.convertBlock(floats, sourceFormat: sourceFormat, outputFormat: outputFormat, converter: converter) else { return }
                    samples16k = converted
                } else {
                    samples16k = floats
                }
                framesRead += blockFrames
                input?.append(samples16k)
                do {
                    try transcript.accept(samples16k, count: samples16k.count)
                } catch {
                    return
                }
                if transcript.doneMs > reportedMs {
                    let st = transcript.checkpoint()
                    let liveWords = st.words.map { DraftWord(speaker: $0.speaker, startMs: $0.startMs, endMs: $0.endMs, text: $0.text) }
                    if !liveWords.isEmpty {
                        config.drafts?.mutate(noteID) { $0.observingWords(liveWords) }
                        onLiveWords?(noteID, liveWords, .parakeet)
                    }
                    let recognition = RecognitionCheckpoint(st)
                    let minRequired = CommittedPrefix.minRequiredCafSourceFrames(
                        consumed16kSamples: UInt64(recognition.position),
                        sourceSampleRateHz: sourceRate,
                        resamplerLookaheadFrames: lookahead
                    )
                    let committedFrames = max(framesRead, minRequired)
                    if committedFrames <= safeThrough {
                        let sha: String
                        do {
                            sha = try prefixHasher.advance(to: committedFrames, using: reader) {
                                cancel.isSet || pressure.shouldYield(minPhysicalMemoryBytes: SpeechCapability.minimumPhysicalMemory)
                            }
                        } catch is CancellationError {
                            return
                        } catch {
                            continue
                        }
                        reportedMs = transcript.doneMs
                        let lastEnd = st.words.map(\.endMs).max() ?? 0
                        let doneMs = max(recognition.doneMs, lastEnd)
                        let now = TranscriptionJob.uptimeMs()
                        let checkpoint = CheckpointState(
                            source: captureURL.lastPathComponent,
                            signature: CheckpointState.signature(of: captureURL),
                            model: SpeechRecognizer.parakeet.checkpointModel(language: ""),
                            segments: TranscriptSegment.segments(of: st.words),
                            doneMs: doneMs,
                            totalMs: 0,
                            elapsedMs: max(0, now - startedAt),
                            inferenceMs: Int64(inferenceNanoseconds / 1_000_000),
                            resumedFromMs: 0,
                            wordsComplete: false,
                            recognition: recognition,
                            speakers: windowSpeakers.flatMap { $0.failed ? nil : $0.checkpoint() },
                            origin: .precompute,
                            recognitionSampleCount: recognition.position,
                            committedPrefix: CommittedPrefix(
                                kind: .cafPcm16LeFrames,
                                sourceSampleRateHz: sourceRate,
                                committedUnitCount: committedFrames,
                                prefixSha256: sha
                            )
                        )
                        if (try? checkpoints.save(checkpoint, for: noteID)) != nil {
                            onCheckpointSaved?(noteID, checkpoint)
                        }
                    }
                }
            } else if continuous {
                await wakeSignal.wait(since: epoch, timeout: pollInterval, cancel: cancel)
            } else {
                break
            }
        }
    }

    private static func detectorInput(_ input: SpeechInput?, from start: Int64, _ audio: PcmAudio) -> [Float] {
        if let held = input?.window(from: start, count: audio.samples.count) { return held }
        var filter = SpeechInputFilter()
        return filter(audio.samples)
    }

    static func convertBlock(
        _ floats: [Float],
        sourceFormat: AVAudioFormat,
        outputFormat: AVAudioFormat,
        converter: AVAudioConverter
    ) -> [Float]? {
        let count = AVAudioFrameCount(floats.count)
        guard let block = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: count) else { return nil }
        block.frameLength = count
        floats.withUnsafeBufferPointer { src in
            block.floatChannelData![0].update(from: src.baseAddress!, count: floats.count)
        }
        let ratio = outputFormat.sampleRate / sourceFormat.sampleRate
        let capacity = AVAudioFrameCount((Double(count) * ratio).rounded(.up)) + 32
        guard let converted = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return nil }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: converted, error: &error) { _, inputStatus in
            if consumed { inputStatus.pointee = .noDataNow; return nil }
            consumed = true
            inputStatus.pointee = .haveData
            return block
        }
        guard status != .error, error == nil else { return nil }
        return Array(UnsafeBufferPointer(start: converted.floatChannelData![0], count: Int(converted.frameLength)))
    }

    // MARK: - Whistle DSP + Checkpoint

    private func followWhistle(
        noteID: UUID,
        captureURL: URL,
        config: WhistleEngine,
        capability: WhistleCapability,
        cancel: CancelFlag,
        continuous: Bool
    ) async {
        var reader: LiveCAFReader?
        while reader == nil {
            let epoch = wakeSignal.currentEpoch()
            if cancel.isSet || pressure.shouldYield(
                minMemoryBytes: Int64(WhistleCapability.loadHeadroom),
                minPhysicalMemoryBytes: PrecomputePressure.minimumPhysicalMemoryBytes
            ) { return }
            if let opened = try? LiveCAFReader(url: captureURL) {
                reader = opened
            } else if continuous {
                await wakeSignal.wait(since: epoch, timeout: pollInterval, cancel: cancel)
            } else {
                return
            }
        }
        guard let reader else { return }
        defer { reader.close() }

        let sourceRate = reader.sampleRate
        guard sourceRate == 48_000 || sourceRate == 16_000 else { return }
        guard let resampler = try? WhistleResampler(rate: sourceRate),
              let vad = try? config.backend.makeVAD(config.bundle) else { return }
        do {
            try await config.backend.prepare(capability, config.bundle)
        } catch {
            return
        }
        await followWhistleLoop(
            noteID: noteID, captureURL: captureURL, reader: reader,
            config: config, capability: capability, resampler: resampler, vad: vad,
            cancel: cancel, continuous: continuous
        )
        _ = await config.backend.close()
    }

    private enum WhistlePersistOutcome {
        case saved
        case skipped
        case cancelled
        case encodeFailed
    }

    private struct WhistleSnapshot {
        var framesRead: UInt64
        var totalSamples: Int
        var finalized: Int
        var gate: WhistleSpeechGate
        var firState: WhistleResampler.State
        var vadState: WhistleVAD.State
        var raw: [Float]
        var segments: [TranscriptSegment]
        var reportedLanguage: String?
    }

    private func followWhistleLoop(
        noteID: UUID,
        captureURL: URL,
        reader: LiveCAFReader,
        config: WhistleEngine,
        capability: WhistleCapability,
        resampler initialResampler: WhistleResampler,
        vad: WhistleSessionBackend.VADHandle,
        cancel: CancelFlag,
        continuous: Bool
    ) async {
        var resampler = initialResampler
        let sourceRate = reader.sampleRate
        let blockFrames = UInt64(sourceRate) // 1 second, matching WhistleAudioReader
        let checkpointIntervalFrames = blockFrames * whistleCheckpointIntervalSeconds
        let lookahead = sourceRate == 48_000 ? Int(LiveCAFReader.firLookaheadFrames) : 0
        var framesRead: UInt64 = 0
        var lastSavedFrames: UInt64 = 0
        var lastSafeThrough: UInt64 = 0
        var raw: [Float] = []
        var base = 0
        var totalSamples = 0
        var finalized = 0
        var gate = WhistleSpeechGate()
        var segments: [TranscriptSegment] = []
        var reportedLanguage: String?
        let maximumRawSamples = 240_128 + 16_000 + 5_120
        let startedAt = TranscriptionJob.uptimeMs()
        var prefixHasher = LiveCAFReader.IncrementalPrefixHasher()
        var stateConsistent = true
        var lastConsistent: WhistleSnapshot?

        // Attempt to resume from a verified Whistle precompute checkpoint (e.g. after thermal/Low Power Mode pause)
        // so paused recordings never drop or re-decode already-settled segments.
        if let loaded = (try? checkpoints.load(noteID)) ?? nil,
           loaded.isPrecompute,
           loaded.source == captureURL.lastPathComponent,
           loaded.model == SpeechRecognizer.whistle.checkpointModel(language: ""),
           let whistleCP = loaded.whistle,
           whistleCP.valid,
           let prefix = loaded.committedPrefix,
           prefix.kind == .cafPcm16LeFrames,
           prefix.sourceSampleRateHz == sourceRate,
           let decodedState = try? PropertyListDecoder().decode(WhistlePipelineState.self, from: whistleCP.state),
           decodedState.version == 1,
           !decodedState.finished {
            let inputCount = Int(whistleCP.sourceFrame)
            let expected = sourceRate == 16_000 ? inputCount : max(0, (inputCount - 49) / 3 + 1)
            let rawStart = decodedState.gate.retainedStart
            let sampleCount = whistleCP.processedSamples - rawStart
            if whistleCP.processedSamples == expected,
               decodedState.gate.valid(at: whistleCP.processedSamples),
               whistleCP.doneSamples >= rawStart,
               sampleCount >= 0,
               sampleCount <= maximumRawSamples,
               decodedState.raw.count == sampleCount * MemoryLayout<Float>.stride {
                var restoredRaw = [Float](repeating: 0, count: sampleCount)
                _ = restoredRaw.withUnsafeMutableBytes { decodedState.raw.copyBytes(to: $0) }
                if restoredRaw.allSatisfy(\.isFinite) {
                    var verifyHasher = LiveCAFReader.IncrementalPrefixHasher()
                    let verifiedSha: String?
                    do {
                        verifiedSha = try verifyHasher.advance(to: prefix.committedUnitCount, using: reader, isCancelled: {
                            cancel.isSet || pressure.shouldYield(
                                minMemoryBytes: Int64(WhistleCapability.windowHeadroom),
                                minPhysicalMemoryBytes: PrecomputePressure.minimumPhysicalMemoryBytes
                            )
                        })
                    } catch is CancellationError {
                        return
                    } catch {
                        verifiedSha = nil
                    }
                    if verifiedSha == prefix.prefixSha256,
                       (try? resampler.restore(decodedState.fir, inputCount: inputCount, outputCount: whistleCP.processedSamples)) != nil,
                       (try? vad.restore(decodedState.vad)) != nil {
                        prefixHasher = verifyHasher
                        framesRead = UInt64(whistleCP.sourceFrame)
                        lastSavedFrames = framesRead
                        raw = restoredRaw
                        base = rawStart
                        totalSamples = whistleCP.processedSamples
                        finalized = whistleCP.doneSamples
                        gate = decodedState.gate
                        segments = loaded.segments
                        reportedLanguage = loaded.reportedLanguage
                        if !segments.isEmpty {
                            onLiveWords?(noteID, segments.flatMap(\.draftWords), .whistle)
                        }
                    }
                }
            }
        }

        while !cancel.isSet && !pressure.shouldYield(
            minMemoryBytes: Int64(WhistleCapability.windowHeadroom),
            minPhysicalMemoryBytes: PrecomputePressure.minimumPhysicalMemoryBytes
        ) {
            let epoch = wakeSignal.currentEpoch()
            guard let safeThrough = try? reader.safeThroughFrame(safetyMarginFrames: safetyMarginFrames) else { break }
            lastSafeThrough = max(lastSafeThrough, safeThrough)
            if framesRead + blockFrames <= safeThrough {
                guard let block = try? reader.readFloats(fromFrame: framesRead, frameCount: blockFrames) else { break }
                stateConsistent = false
                framesRead += blockFrames
                let pcm = resampler.feed(block, final: false)
                guard pcm.allSatisfy(\.isFinite) else { break }
                raw.append(contentsOf: pcm)
                totalSamples += pcm.count

                let boundaries: [WhistleSegment]
                do {
                    boundaries = try gate.feed(pcm) { frame in
                        if cancel.isSet || pressure.shouldYield(
                            minMemoryBytes: Int64(WhistleCapability.windowHeadroom),
                            minPhysicalMemoryBytes: PrecomputePressure.minimumPhysicalMemoryBytes
                        ) {
                            throw CancellationError()
                        }
                        return try vad.probability(frame)
                    }
                } catch {
                    break
                }
                let safeThroughSample = gate.retainedStart
                var abortedBlock = false
                for boundary in boundaries {
                    if cancel.isSet || pressure.shouldYield(
                        minMemoryBytes: Int64(WhistleCapability.windowHeadroom),
                        minPhysicalMemoryBytes: PrecomputePressure.minimumPhysicalMemoryBytes
                    ) {
                        abortedBlock = true
                        break
                    }
                    guard boundary.startSample >= base, boundary.endSample <= base + raw.count,
                          boundary.endSample - boundary.startSample <= 240_128 else {
                        abortedBlock = true
                        break
                    }
                    let offset = Double(boundary.startSample) / 16_000
                    let slice = Array(raw[(boundary.startSample - base)..<(boundary.endSample - base)])
                    guard let result = try? await config.backend.transcribe(slice, capability, config.bundle, nil, nil) else {
                        abortedBlock = true
                        break
                    }
                    let segmentEnd = Double(boundary.endSample) / 16_000
                    let words = result.words.map { word in
                        let start = min(segmentEnd, max(offset, offset + word.start))
                        let end = max(start, min(segmentEnd, offset + word.end))
                        return TimedWord(text: word.word, start: start, end: end)
                    }
                    let segment = TranscriptSegment(text: result.text, start: offset, end: segmentEnd, words: words)
                    if !segment.text.isEmpty {
                        segments.append(segment)
                        onLiveWords?(noteID, segments.flatMap(\.draftWords), .whistle)
                    }
                    if let known = TranscriptLanguage.known(result.language) {
                        reportedLanguage = reportedLanguage == nil || reportedLanguage == known ? known : "mul"
                    }
                    finalized = max(finalized, boundary.endSample)
                }
                if abortedBlock { break }
                finalized = max(finalized, safeThroughSample)
                let discard = min(raw.count, max(0, safeThroughSample - base))
                raw.removeFirst(discard)
                base += discard
                guard raw.count <= maximumRawSamples else { break }
                stateConsistent = true
                lastConsistent = WhistleSnapshot(
                    framesRead: framesRead,
                    totalSamples: totalSamples,
                    finalized: finalized,
                    gate: gate,
                    firState: resampler.state,
                    vadState: vad.state(),
                    raw: raw,
                    segments: segments,
                    reportedLanguage: reportedLanguage
                )

                if framesRead - lastSavedFrames >= checkpointIntervalFrames {
                    let outcome = persistWhistleCheckpoint(
                        noteID: noteID,
                        captureURL: captureURL,
                        reader: reader,
                        sourceRate: sourceRate,
                        lookahead: lookahead,
                        framesRead: framesRead,
                        safeThrough: safeThrough,
                        totalSamples: totalSamples,
                        finalized: finalized,
                        gate: gate,
                        firState: resampler.state,
                        vadState: vad.state(),
                        raw: raw,
                        segments: segments,
                        reportedLanguage: reportedLanguage,
                        startedAt: startedAt,
                        prefixHasher: &prefixHasher,
                        cancel: cancel,
                        allowWhenCancelled: false
                    )
                    switch outcome {
                    case .saved:
                        lastSavedFrames = framesRead
                    case .cancelled:
                        // Cancelled mid-hash during periodic save: exit loop and flush cleanly below.
                        break
                    case .encodeFailed:
                        return
                    case .skipped:
                        break
                    }
                    if outcome == .cancelled { break }
                }
            } else if continuous {
                await wakeSignal.wait(since: epoch, timeout: pollInterval, cancel: cancel)
            } else {
                break
            }
        }

        // Always flush settled Whistle work accumulated since the last periodic checkpoint on
        // Pause, Stop, Yield, or clean loop exit so no settled work is lost (`D111` §4).
        if lastSafeThrough > 0 {
            let flushSafeThrough = (try? reader.safeThroughFrame(safetyMarginFrames: safetyMarginFrames)) ?? lastSafeThrough
            if stateConsistent, framesRead > lastSavedFrames {
                let outcome = persistWhistleCheckpoint(
                    noteID: noteID,
                    captureURL: captureURL,
                    reader: reader,
                    sourceRate: sourceRate,
                    lookahead: lookahead,
                    framesRead: framesRead,
                    safeThrough: max(lastSafeThrough, flushSafeThrough),
                    totalSamples: totalSamples,
                    finalized: finalized,
                    gate: gate,
                    firState: resampler.state,
                    vadState: vad.state(),
                    raw: raw,
                    segments: segments,
                    reportedLanguage: reportedLanguage,
                    startedAt: startedAt,
                    prefixHasher: &prefixHasher,
                    cancel: cancel,
                    allowWhenCancelled: true
                )
                if outcome == .saved {
                    lastSavedFrames = framesRead
                }
            } else if !stateConsistent, let snap = lastConsistent, snap.framesRead > lastSavedFrames {
                let outcome = persistWhistleCheckpoint(
                    noteID: noteID,
                    captureURL: captureURL,
                    reader: reader,
                    sourceRate: sourceRate,
                    lookahead: lookahead,
                    framesRead: snap.framesRead,
                    safeThrough: max(lastSafeThrough, flushSafeThrough),
                    totalSamples: snap.totalSamples,
                    finalized: snap.finalized,
                    gate: snap.gate,
                    firState: snap.firState,
                    vadState: snap.vadState,
                    raw: snap.raw,
                    segments: snap.segments,
                    reportedLanguage: snap.reportedLanguage,
                    startedAt: startedAt,
                    prefixHasher: &prefixHasher,
                    cancel: cancel,
                    allowWhenCancelled: true
                )
                if outcome == .saved {
                    lastSavedFrames = snap.framesRead
                }
            }
        }
    }

    private func persistWhistleCheckpoint(
        noteID: UUID,
        captureURL: URL,
        reader: LiveCAFReader,
        sourceRate: Int,
        lookahead: Int,
        framesRead: UInt64,
        safeThrough: UInt64,
        totalSamples: Int,
        finalized: Int,
        gate: WhistleSpeechGate,
        firState: WhistleResampler.State,
        vadState: WhistleVAD.State,
        raw: [Float],
        segments: [TranscriptSegment],
        reportedLanguage: String?,
        startedAt: Int64,
        prefixHasher: inout LiveCAFReader.IncrementalPrefixHasher,
        cancel: CancelFlag,
        allowWhenCancelled: Bool
    ) -> WhistlePersistOutcome {
        let minRequired = CommittedPrefix.minRequiredCafSourceFrames(
            consumed16kSamples: UInt64(max(0, totalSamples)),
            sourceSampleRateHz: sourceRate,
            resamplerLookaheadFrames: lookahead
        )
        let committedFrames = max(framesRead, minRequired)
        guard committedFrames <= safeThrough else { return .skipped }

        let pipelineState = WhistlePipelineState(
            version: 1,
            finished: false,
            gate: gate,
            fir: firState,
            vad: vadState,
            raw: raw.withUnsafeBufferPointer { Data(buffer: $0) }
        )
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let stateBytes = try? encoder.encode(pipelineState) else { return .encodeFailed }
        let whistleCP = WhistleCheckpoint(
            sourceFrame: Int64(framesRead),
            processedSamples: totalSamples,
            doneSamples: finalized,
            state: stateBytes
        )
        let sha: String
        do {
            sha = try prefixHasher.advance(
                to: committedFrames,
                using: reader,
                checkTaskCancellation: !allowWhenCancelled
            ) {
                allowWhenCancelled
                    ? false
                    : (cancel.isSet || pressure.shouldYield(minMemoryBytes: Int64(WhistleCapability.windowHeadroom)))
            }
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .skipped
        }
        let now = TranscriptionJob.uptimeMs()
        var checkpoint = CheckpointState(
            source: captureURL.lastPathComponent,
            signature: CheckpointState.signature(of: captureURL),
            model: SpeechRecognizer.whistle.checkpointModel(language: ""),
            segments: segments,
            doneMs: whistleCP.doneMs,
            totalMs: 0,
            elapsedMs: max(0, now - startedAt),
            inferenceMs: max(0, now - startedAt),
            resumedFromMs: 0,
            wordsComplete: false,
            recognition: nil,
            speakers: nil,
            origin: .precompute,
            recognitionSampleCount: Int64(totalSamples),
            committedPrefix: CommittedPrefix(
                kind: .cafPcm16LeFrames,
                sourceSampleRateHz: sourceRate,
                committedUnitCount: committedFrames,
                prefixSha256: sha
            )
        )
        checkpoint.reportedLanguage = reportedLanguage
        checkpoint.whistle = whistleCP
        if (try? checkpoints.save(checkpoint, for: noteID)) != nil {
            onCheckpointSaved?(noteID, checkpoint)
            return .saved
        }
        return .skipped
    }
}
