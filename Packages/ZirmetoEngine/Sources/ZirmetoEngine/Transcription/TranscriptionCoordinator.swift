import Foundation
import Observation
import os
import ZirmetoNotebook

/// The durable transcription queue: queue actions, the drain loop that runs one job at a time in queue order, holds,
/// the launch repair and the background time jobs run in. One per app run.
///
/// - Every queue transition (claim, outcome, dequeue, trash, Start over) runs in one serial section over `JobStore`,
///   so a job's outcome and a user action never interleave.
/// - Nothing reads the queue before `reconcileOnStart` has repaired it; queue actions wait for it.
/// - `note.json` keeps the coarse `status` (and the failure of a failed job) in step with the job, for older readers.
///
/// The `TranscriptionCoordinator+*.swift` extensions split this class by topic and share its internals; each one's
/// header names the internals it touches. The observed state (`state`, `isReady`, `loadFailure`) is written only in
/// this file, through `refresh`, `setHold`, `setRunning`, `markTrashed`, `markReady` and `recordLoadFailure`.
@MainActor @Observable
public final class TranscriptionCoordinator {
    /// The coordinator's collaborators; the app passes its adapters, tests pass fakes.
    public struct Parts {
        public var jobs: JobStore
        public var notes: NoteStore
        public var runner: any TranscriptionJobRunning
        public var checkpoints: any JobCheckpoints
        public var consent: ModelConsent
        public var recognizer: String?
        public var recognizerChoice: (@MainActor @Sendable () -> String?)?
        @MainActor var selectedRecognizer: String? {
            if let recognizerChoice { return recognizerChoice() }
            return recognizer
        }
        public var consentForRecognizer: (@MainActor @Sendable (String?) -> ModelConsent)?
        /// The recognizer that takes over a job whose own recognizer failed with `failure` (`RecognizerFallback`), or
        /// nil when the job fails as it is. Asked only for failures a second recognizer can get past.
        public var fallbackRecognizer: (@MainActor @Sendable (_ job: Job, _ failure: JobFailure) async -> String?)?
        /// Retired recognizers whose stored jobs always migrate to the active selected recognizer (D-1662 / D-1665).
        public var retiredRecognizers: Set<String> = [SpeechRecognizer.whistle.rawValue]
        public var notifier: any Notifier
        public var background: any BackgroundRunner
        public var clock: any AppClock
        /// The title of the system's progress while a note with this title is transcribed.
        public var backgroundTitle: @MainActor (_ noteTitle: String) -> String
        /// The subtitle of the system's progress while the queue transcribes.
        public var backgroundSubtitle: String
        /// The running job's progress that the Note screen and the Library rows read: it is told when each job
        /// begins, each of its events in order, and when it ends. The system's progress follows it when it is given.
        public var progress: JobProgress?
        /// Optional producer time, captured before events enter the asynchronous delivery queue.
        public var eventUptimeMs: (@Sendable () -> Int64)?
        /// Drains the recording-time CAF worker before any saved job starts or model files are removed.
        public var onPreemptPrecompute: (@MainActor @Sendable () async -> Void)?
        /// Optional audio-work preemption lease callbacks (e.g. `SemanticSearchService.beginPreemption` /
        /// `endPreemption`), held for the entire lifetime of each running transcription/diarization job so
        /// embedding inference cannot reload while audio inference runs.
        public var onBeginAudioWork: (@Sendable () async -> Void)?
        public var onEndAudioWork: (@Sendable () async -> Void)?
        /// Optional audio compressor used to convert a preserved `capture.caf` to `audio.m4a` once transcription ends.
        public var audio: (any AudioProcessing)?
        /// Optional per-note read/write lease coordinating audio exports against post-transcription M4A publication.
        public var audioLeases: AudioSourceLeases?
        /// Returns true when the note's audio file is actively held (e.g. by playback) and must not be swapped.
        public var isAudioInUse: (@MainActor @Sendable (UUID) -> Bool)?

        public init(jobs: JobStore, notes: NoteStore, runner: any TranscriptionJobRunning,
                    checkpoints: any JobCheckpoints, consent: ModelConsent, notifier: any Notifier,
                    background: any BackgroundRunner, clock: any AppClock,
                    backgroundTitle: @escaping @MainActor (_ noteTitle: String) -> String = { "Transcribing “\($0)”" },
                    backgroundSubtitle: String = "Your audio stays on this device",
                    progress: JobProgress? = nil, recognizer: String? = nil,
                    recognizerChoice: (@MainActor @Sendable () -> String?)? = nil,
                    consentForRecognizer: (@MainActor @Sendable (String?) -> ModelConsent)? = nil,
                    fallbackRecognizer: (@MainActor @Sendable (_ job: Job, _ failure: JobFailure) async -> String?)? = nil,
                    retiredRecognizers: Set<String> = [SpeechRecognizer.whistle.rawValue],
                    eventUptimeMs: (@Sendable () -> Int64)? = nil,
                    onPreemptPrecompute: (@MainActor @Sendable () async -> Void)? = nil,
                    onBeginAudioWork: (@Sendable () async -> Void)? = nil,
                    onEndAudioWork: (@Sendable () async -> Void)? = nil,
                    audio: (any AudioProcessing)? = nil,
                    audioLeases: AudioSourceLeases? = nil,
                    isAudioInUse: (@MainActor @Sendable (UUID) -> Bool)? = nil) {
            self.jobs = jobs; self.notes = notes; self.runner = runner; self.checkpoints = checkpoints
            self.consent = consent; self.notifier = notifier; self.background = background; self.clock = clock
            self.backgroundTitle = backgroundTitle; self.backgroundSubtitle = backgroundSubtitle
            self.eventUptimeMs = eventUptimeMs
            self.progress = progress; self.recognizer = recognizer; self.recognizerChoice = recognizerChoice; self.consentForRecognizer = consentForRecognizer
            self.fallbackRecognizer = fallbackRecognizer; self.retiredRecognizers = retiredRecognizers
            self.onPreemptPrecompute = onPreemptPrecompute
            self.onBeginAudioWork = onBeginAudioWork
            self.onEndAudioWork = onEndAudioWork
            self.audio = audio
            self.audioLeases = audioLeases
            self.isAudioInUse = isAudioInUse
        }
    }

    public private(set) var state = ProcessingState()
    /// The composed state, including changes requested by a synchronous observer of the previous publication.
    @ObservationIgnored private var pendingState = ProcessingState()
    @ObservationIgnored private var publishingState = false
    /// The launch repair has run and the queue may be read.
    public private(set) var isReady = false
    /// A drain loop runs: a job runs or is about to be claimed.
    public var isDraining: Bool { drainTask != nil }
    /// Why the stored queue could not be read at launch, for the notice that tells it; nil when it was read.
    public private(set) var loadFailure: JobStore.Failure?

    @ObservationIgnored let parts: Parts
    @ObservationIgnored let settings: SettingsStore
    @ObservationIgnored let lock = SerialLock()
    @ObservationIgnored let readiness = OneShot()
    @ObservationIgnored var active: Active?
    @ObservationIgnored var drainTask: Task<Void, Never>?
    /// Saved work takes precedence through the gaps between decoder calls,
    /// speaker analysis and consecutive jobs. Model deletion also needs it.
    @ObservationIgnored public var onRecordingWorkBlocked: (@MainActor @Sendable (Bool) -> Void)?
    enum RecordingBlocker { case queue, modelRemoval }
    @ObservationIgnored var recordingBlockers = Set<RecordingBlocker>()
    @ObservationIgnored var rerun = false
    @ObservationIgnored var visible = false
    /// The background time of the drain loop, held from its first claim until the queue is empty or held; nil once
    /// iOS took it back.
    @ObservationIgnored var background: BackgroundToken?
    /// The progress the system shows while the drain runs; each job reports into it from 0.
    @ObservationIgnored var backgroundProgress = Progress(totalUnitCount: 100)
    /// Notes in Recently Deleted (read at launch, then kept in step by Trash and Restore). Their jobs never start or
    /// count as waiting, even before the note write lands.
    @ObservationIgnored var trashed: Set<UUID> = []
    /// Notes whose recorded audio is still being written (`beginFinalizing`); they cannot be queued yet.
    @ObservationIgnored var finalizing: Set<UUID> = []
    /// Notes waiting for their job to end on their way to Recently Deleted (`trash(_:then:)`); they cannot be queued
    /// meanwhile.
    @ObservationIgnored var trashing: Set<UUID> = []
    /// The system stops whose pause write has not run yet (`systemStop`), each until the end of its serial section;
    /// Zirmeto coming to the screen waits for them before it reads the queue.
    @ObservationIgnored var systemStopWrites: [UUID: Task<Void, Never>] = [:]
    /// How many system stops this run has had: an activation clears the system hold only when no stop came after it
    /// read the hold.
    @ObservationIgnored var systemStops = 0
    /// An activation is queueing the system's paused jobs again (`resumeSystemPause`): another one finds nothing to
    /// do. In memory only: after a kill the stored hold and jobs still say what to resume.
    @ObservationIgnored var resumingSystemPause = false
    /// Notes whose system stop could not store their job as paused (a failed write of the queue): the job is still
    /// stored as running until its run's own outcome is stored. Meanwhile an activation keeps the system hold, which
    /// is what makes a later one resume the job.
    @ObservationIgnored var unresolvedSystemStops: Set<UUID> = []
    /// Pending note IDs waiting in the bounded (serial, max concurrency = 1) post-transcription and
    /// launch-recovery M4A compression queue, in FIFO order without duplicates.
    struct PendingCompression {
        let noteID: UUID
        let drainGeneration: UInt64?
    }
    @ObservationIgnored var pendingCompressionQueue: [PendingCompression] = []
    /// Monotonic generation counter incremented whenever `drain()` starts or re-arms a drain cycle.
    @ObservationIgnored var drainGeneration: UInt64 = 0
    /// Highest drain generation whose post-transcription compressions have been suppressed (by drain
    /// background expiration, `systemStop()`, or `stopAll()`). Any drain-scheduled compression with
    /// `generation <= drainCompressionSuppressedGeneration` is skipped without starting or acquiring
    /// background time.
    @ObservationIgnored var drainCompressionSuppressedGeneration: UInt64 = 0
    /// The single worker task draining `pendingCompressionQueue` one note at a time (nil when idle).
    @ObservationIgnored var compressionWorkerTask: Task<Void, Never>?
    /// The note ID currently being inspected or compressed by `compressionWorkerTask` (nil when idle).
    @ObservationIgnored var activeCompressionNoteID: UUID?
    /// Cancels the currently running off-main inspection or export when background time expires.
    @ObservationIgnored var activeCompressionCancel: (@MainActor () -> Void)?
    /// Set when the active compression's background time expires so publication is skipped even if export finishes.
    @ObservationIgnored var activeCompressionCancelled = false
    /// True while `drainLoop` has finished transcribing and is only awaiting post-transcription compressions.
    @ObservationIgnored var awaitingPostTranscriptionCompressions = false
    /// Continuation woken when `drainLoop` is waiting on post-transcription compressions and either
    /// new queue work arrives (`drain()`) or the compression worker finishes.
    @ObservationIgnored var compressionWaitContinuation: CheckedContinuation<Void, Never>?
    @ObservationIgnored let log = Logger(subsystem: "io.codemyriad.zirmeto", category: "queue")

    /// How an interrupted job ends: `discard` (Start over) drops its work, `keep` pauses it with its progress, and
    /// `restore` (Cancel of a download) puts the note back to its state from before.
    enum CancelMode { case discard, keep, restore }

    /// The job that runs now.
    final class Active {
        let job: Job
        let title: String
        let drainGeneration: UInt64
        let stop = StopSignal()
        let finished = OneShot()
        var cancel: CancelMode?
        /// A delivered success has already sealed the transcript, even while the runner still owns its resources.
        var hasSealedOutcome = false
        /// Set before publication: repeated Stop from a willSet observer must not recursively acknowledge itself.
        var hasAcknowledgedStop = false
        var run: Task<JobOutcome, Never>?
        var events: Task<Void, Never>?

        var noteID: UUID { job.noteID }

        init(job: Job, title: String, drainGeneration: UInt64) {
            self.job = job
            self.title = title
            self.drainGeneration = drainGeneration
        }
    }

    public init(_ parts: Parts, settings: SettingsStore) {
        self.parts = parts
        self.settings = settings
        state.hold = settings.queueHold
        pendingState = state
    }

    // MARK: Queue actions

    /// Transcribe, Transcribe again, Resume and Try again: puts the note at the back of the queue and starts the queue
    /// when nothing holds it. Without consent the job becomes "Ready to transcribe" and nothing is downloaded.
    @discardableResult
    public func transcribe(_ noteID: UUID, kind: JobKind = .transcribe, origin: StartOrigin = .screen) async -> TranscribeOutcome {
        if let refusal = admissionRefusal(noteID) { return .refused(refusal) }
        await readiness.wait()
        // A job asked to stop may still be ending: this request waits for its outcome, so that outcome never
        // overwrites it and the note is queued again once it has ended.
        if let current = active, current.noteID == noteID {
            let stopping = current.stop.request != nil || current.cancel != nil
            let stillRunning = await parts.jobs.job(noteID)?.state == .running
            if stopping || !stillRunning { await current.finished.wait() }
        }
        guard let note = await parts.notes.note(noteID) else { return .refused(.noNote) }
        if let refusal = EnqueueRules.refusal(for: note) { return .refused(refusal) }
        guard await parts.jobs.isWritable else { return .refused(.queueUnavailable) }
        // Freeze one default before any asynchronous eligibility/consent checks. Verification or a preference
        // change during those checks applies to the next request, never to the job whose consent we just checked.
        let selectedRecognizer = parts.selectedRecognizer
        let language = await language(for: noteID, kind: kind)
        let consent = await consent(for: noteID, selected: selectedRecognizer)
        if let failure = await consent.unavailability(kind, language ?? "") {
            return .refused(.speechUnavailable(failure))
        }
        guard await consent.allows(kind, language ?? "") else {
            return await lock.run { await needConsent(noteID, kind: kind, language: language, selected: selectedRecognizer) }
        }
        let resume = await parts.jobs.job(noteID)?.state == .paused
        if EnqueueRules.clears(settings.queueHold, origin: origin, resume: resume) { setHold(nil) }
        let outcome = await lock.run { await enqueue(noteID, kind: kind, language: language, selected: selectedRecognizer) }
        if case .queued = outcome, settings.queueHold == nil { drain() }
        return outcome
    }

    /// "Stop and keep progress" on the note that runs now. False when it does not run or has already sealed its
    /// result. Acknowledges admission at once; the worker still owns its resources until its outcome is recorded.
    @discardableResult
    public func stop(_ noteID: UUID) -> Bool {
        guard let current = active, current.noteID == noteID, !current.hasSealedOutcome else { return false }
        current.stop.stop(.pause(.user))
        guard !current.hasAcknowledgedStop else { return true }
        current.hasAcknowledgedStop = true
        updateState { _ in }
        // A new job can be stopped from its running snapshot's willSet, before its progress has begun. Do not
        // acknowledge that Stop on the preceding note's progress; start() applies it after begin in that case.
        if parts.progress?.noteID == current.noteID { parts.progress?.apply(.stopping) }
        return true
    }

    /// Stop from outside the note: holds the queue, then stops the running note with its progress.
    public func stopAll() {
        setHold(.user)
        suppressDrainCompressions()
        if let current = active { stop(current.noteID) }
    }

    /// Continue: clears the hold and starts the queue.
    public func continueQueue() {
        setHold(nil)
        drain()
    }

    /// "Remove from queue" on a queued note.
    @discardableResult
    public func dequeue(_ noteID: UUID) async -> DequeueOutcome {
        await leaveQueuedWhileFinalizing(noteID)
        await readiness.wait()
        return await lock.run {
            guard await parts.jobs.job(noteID)?.state == .queued else { return .notQueued }
            let outcome: DequeueOutcome
            if case .saved = await parts.checkpoints.status(of: noteID) {
                await markPaused(noteID, .user)
                outcome = .paused
            } else {
                await write { try await $0.remove(noteID) }
                outcome = .removed
            }
            await mirror(noteID)
            await refresh()
            return outcome
        }
    }

    /// Removes the failed job of a note whose failure was dismissed. A recording too long to transcribe cannot use
    /// its saved progress again, so that goes with it.
    public func clearFailed(_ noteID: UUID) async {
        await readiness.wait()
        await lock.run {
            guard let job = await parts.jobs.job(noteID), job.state == .failed else { return }
            if job.failure == .long { await discardWork(noteID) } else { await write { try await $0.remove(noteID) } }
            await mirror(noteID, clearingFailure: true)
            await refresh()
        }
    }

    /// Start over: stops the job if it runs, discards its saved progress, then queues the note again with the kind it
    /// had.
    @discardableResult
    public func startOver(_ noteID: UUID, origin: StartOrigin = .screen) async -> TranscribeOutcome {
        await readiness.wait()
        let kind = await parts.jobs.job(noteID)?.kind ?? .transcribe
        await cancel(noteID, discard: true)
        return await transcribe(noteID, kind: kind, origin: origin)
    }

    /// Interrupts the job of the note and waits until its outcome is written. With `discard` its `work/` goes and the
    /// job is removed; without, it is paused by the user with its progress. A note that does not run only loses its
    /// work with `discard`. Returns whether the note was running.
    @discardableResult
    public func cancel(_ noteID: UUID, discard: Bool) async -> Bool {
        await readiness.wait()
        let current: Active? = await lock.run {
            if let current = active, current.noteID == noteID {
                // Set inside the section: the outcome is written inside one too, so it always sees the mode.
                current.cancel = discard ? .discard : .keep
                return current
            }
            if discard {
                await discardWork(noteID)
                await mirror(noteID)
                await refresh()
            }
            return nil
        }
        guard let current else { return false }
        current.stop.stop(.cancel)
        await current.finished.wait()
        return true
    }

    /// Returns once the job running for the note, if any, has ended and its outcome is written.
    public func waitForJob(of noteID: UUID) async {
        guard let current = active, current.noteID == noteID else { return }
        await current.finished.wait()
    }

    // MARK: Observed state: its only writers

    /// Reads the stored jobs into `state`: the jobs, the queue without the trashed notes, and the hold.
    func refresh() async {
        let all = await parts.jobs.all()
        updateState { next in
            next.jobs = Dictionary(uniqueKeysWithValues: all.map { ($0.noteID, $0) })
            next.queue = all.filter { $0.state == .queued && !trashed.contains($0.noteID) }.map(\.noteID)
            next.hold = settings.queueHold
        }
    }

    func setHold(_ hold: QueueHold?) {
        settings.queueHold = hold
        updateState { $0.hold = hold }
    }

    /// The running job as the Note screen and the Library show it; nil once it ended.
    func setRunning(_ running: RunningJob?) {
        updateState { $0.running = running }
    }

    /// The note went to Recently Deleted: its job never starts or counts as waiting from now on.
    func markTrashed(_ noteID: UUID) {
        trashed.insert(noteID)
        updateState { $0.queue.removeAll { $0 == noteID } }
    }

    /// Compose changes before notifying observers. Observation calls willSet before committing the value and
    /// unregisters its one-shot callback only after that callback returns. A nested writer therefore updates the
    /// pending value without notifying recursively; the outer writer publishes it before returning to its caller.
    private func updateState(_ update: (inout ProcessingState) -> Void) {
        update(&pendingState)
        if let current = active, current.hasAcknowledgedStop, pendingState.running?.noteID == current.noteID {
            pendingState.running?.phase = .stopping
        }
        guard !publishingState else { return }
        publishingState = true
        defer { publishingState = false }
        while pendingState != state {
            let next = pendingState
            state = next
        }
    }

    /// The launch repair has run: queue actions stop waiting, and a waiting queue starts when Zirmeto is on screen.
    func markReady() {
        guard !isReady else { return }
        isReady = true
        readiness.signal()
        if visible { Task { await startWaitingQueue() } }
    }

    func recordLoadFailure(_ error: any Error) {
        log.error("Cannot read the queue: \(String(describing: error))")
        loadFailure = error as? JobStore.Failure ?? .readOnly
    }

    // MARK: Notifications

    /// The result notification of `outcome` (`ResultNotification.announcing`), only while Zirmeto is not on the screen.
    func announce(_ current: Active, _ outcome: JobOutcome) async {
        guard !visible else { return }
        let sealed = outcome == .done || outcome == .adoptPending
        let note = sealed ? await parts.notes.note(current.noteID) : nil
        guard let notification = ResultNotification.announcing(outcome, noteID: current.noteID, title: current.title,
                                                               note: note) else { return }
        await parts.notifier.post(notification)
    }

    func notifyHidden(_ noteID: UUID, _ title: String, _ kind: ResultNotification.Kind) async {
        guard !visible else { return }
        await parts.notifier.post(ResultNotification(noteID: noteID, title: title, kind: kind))
    }
}
