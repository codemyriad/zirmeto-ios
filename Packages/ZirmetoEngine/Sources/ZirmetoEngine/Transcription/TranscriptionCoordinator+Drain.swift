import Foundation
import Synchronization
import ZirmetoNotebook

/// The drain loop: one job at a time in queue order, in the background time it holds, and the system's Stop.
///
/// Touches: `drainTask`, `rerun`, `background`, `backgroundProgress`, `systemStopWrites`,
/// `systemStops` and `unresolvedSystemStops` (main actor); `active` and
/// the outcome writes inside `lock`'s section; the running job only through `setRunning`, the hold through `setHold`.
extension TranscriptionCoordinator {
    private func blockRecordingWork(_ reason: RecordingBlocker) {
        if recordingBlockers.insert(reason).inserted, recordingBlockers.count == 1 {
            onRecordingWorkBlocked?(true)
        }
    }

    private func allowRecordingWork(_ reason: RecordingBlocker) {
        if recordingBlockers.remove(reason) != nil, recordingBlockers.isEmpty {
            onRecordingWorkBlocked?(false)
        }
    }

    /// Starts the drain loop, or makes the running one look at the queue again before it ends.
    public func drain() {
        guard isReady else { return }
        drainGeneration &+= 1
        if drainTask != nil {
            rerun = true
            wakeCompressionWait()
            return
        }
        drainTask = Task { await drainLoop() }
    }

    /// Waits until no drain loop runs.
    public func awaitIdle() async {
        while let task = drainTask { await task.value }
    }

    var hasPendingOrActiveCompressions: Bool {
        compressionWorkerTask != nil || !pendingCompressionQueue.isEmpty
    }

    /// Waits until any scheduled post-transcription `capture.caf` -> `audio.m4a` compressions finish.
    public func awaitPostTranscriptionCompressions() async {
        while let task = compressionWorkerTask { await task.value }
    }

    /// Runs `work` exclusively against queue claims and enqueue transitions when no job is active (`active == nil`),
    /// holding `lock` across the entire async `work` closure so no queued job can claim or start while model files
    /// are being removed, consent is cleared, and status is refreshed. Returns `nil` when a job is already active.
    public func withIdleModelExclusion<T>(_ work: () async throws -> T) async throws -> T? {
        guard active == nil else { return nil }
        let result: T? = try await lock.run {
            guard active == nil else { return nil }
            blockRecordingWork(.modelRemoval)
            defer { allowRecordingWork(.modelRemoval) }
            await parts.onPreemptPrecompute?()
            return try await work()
        }
        if result != nil, !state.queue.isEmpty, settings.queueHold == nil {
            drain()
        }
        return result
    }

    /// Claims and runs queued jobs one at a time until the queue is empty or held. One background time covers the
    /// whole loop: it begins with the first claim, while Zirmeto is on the screen, and each next job only gives it its
    /// title, so iOS keeps the queue going after Zirmeto leaves the screen. A job starts only once its background time
    /// is held and has its title.
    func drainLoop() async {
        repeat {
            rerun = false
            while settings.queueHold == nil, let next = await lock.run({ await claim() }) {
                await runOne(next)
            }
            allowRecordingWork(.queue)
            if !rerun, hasPendingOrActiveCompressions {
                awaitingPostTranscriptionCompressions = true
                await awaitPostTranscriptionCompressionsOrNewWork()
                awaitingPostTranscriptionCompressions = false
            }
        } while rerun
        if let background { parts.background.end(background) }
        background = nil
        drainTask = nil
        allowRecordingWork(.queue)
    }

    private func awaitPostTranscriptionCompressionsOrNewWork() async {
        while !rerun, hasPendingOrActiveCompressions {
            await withCheckedContinuation { continuation in
                compressionWaitContinuation = continuation
            }
        }
    }

    private func wakeCompressionWait() {
        guard let continuation = compressionWaitContinuation else { return }
        compressionWaitContinuation = nil
        continuation.resume()
    }

    func holdBackgroundTime(for current: Active) {
        let title = parts.backgroundTitle(current.title)
        backgroundProgress.completedUnitCount = 0
        if let background {
            parts.background.update(background, title: title)
            return
        }
        // A new progress each time: a progress joins the system's task only once.
        backgroundProgress = Progress(totalUnitCount: 100)
        background = parts.background.begin(title: title, subtitle: parts.backgroundSubtitle,
                                            progress: backgroundProgress) { [weak self] in
            // The runner ends the token right after this; an ended token never expires, so this is the drain's.
            guard let self else { return }
            self.background = nil
            self.suppressDrainCompressions()
            let onlyCompressing = self.active == nil
                && ((self.awaitingPostTranscriptionCompressions && !self.rerun) || self.state.queue.isEmpty)
            if !onlyCompressing {
                self.systemStop()
            }
        }
    }

    func suppressDrainCompressions() {
        drainCompressionSuppressedGeneration = max(drainCompressionSuppressedGeneration, drainGeneration)
        cancelPostTranscriptionCompressions()
    }

    func cancelPostTranscriptionCompressions() {
        pendingCompressionQueue.removeAll()
        activeCompressionCancelled = true
        activeCompressionCancel?()
    }

    /// The next queued job of a live note becomes running and `active`; nil when there is none or the queue cannot be
    /// written now (the job then stays queued for the next drain).
    func claim() async -> Active? {
        let skipped = Set(await parts.notes.all().filter { $0.trashedAt != nil }.map(\.id)).union(trashed)
        while true {
            let claimed: Job?
            do { claimed = try await parts.jobs.claimNext(now: parts.clock.now, skipping: skipped) } catch {
                log.error("Cannot claim the next job: \(String(describing: error))")
                return nil
            }
            guard var job = claimed else { return nil }
            guard let note = await parts.notes.note(job.noteID) else {
                await write { try await $0.remove(job.noteID) }
                continue
            }
            // Re-route queued retired Whistle jobs to the active selected recognizer regardless of fallbackFailure,
            // discarding only incompatible checkpoint cursor files AFTER the write succeeds so draft speaker names
            // and audio are preserved (D-1662 / D-1665).
            if let prev = job.recognizer, parts.retiredRecognizers.contains(prev), job.kind != .speakersOnly,
               let selected = parts.selectedRecognizer,
               !parts.retiredRecognizers.contains(selected),
               SpeechRecognizer(rawValue: selected) != nil {
                if let migrated = (await write({
                    try await $0.transition(job.noteID, now: self.parts.clock.now) { entry in
                        entry.recognizer = selected
                        entry.doneMs = 0
                        entry.totalMs = nil
                        entry.words = 0
                    }
                })) ?? nil {
                    try? await parts.checkpoints.discardCheckpointOnly(job.noteID)
                    job = migrated
                }
            }
            let current = Active(job: job, title: note.title, drainGeneration: drainGeneration)
            holdBackgroundTime(for: current)
            start(current)
            await mirror(job.noteID)
            await refresh()
            return current
        }
    }

    func start(_ current: Active) {
        blockRecordingWork(.queue)
        active = current
        setRunning(RunningJob(noteID: current.noteID, title: current.title))
        let speedModel = current.job.kind == .speakersOnly ? nil : (current.job.recognizer ?? parts.selectedRecognizer)
        let initialSpeed = speedModel.flatMap { settings.processingSpeed(for: $0) }
        parts.progress?.begin(current.noteID, finalizationMs: settings.finalizationMs,
                              initialSpeed: initialSpeed, model: speedModel)
        if current.hasAcknowledgedStop { parts.progress?.apply(.stopping) }
        let (events, sink) = AsyncStream.makeStream(of: (JobEvent, Int64?).self)
        current.events = Task { [weak self] in
            for await (event, receivedAt) in events { self?.apply(event, to: current, receivedAt: receivedAt) }
        }
        let runner = parts.runner, job = current.job, stop = current.stop, eventUptimeMs = parts.eventUptimeMs
        let beginAudioWork = parts.onBeginAudioWork, endAudioWork = parts.onEndAudioWork
        let preempt = parts.onPreemptPrecompute
        current.run = Task.detached {
            // Claim is common to Continue, activation, enqueue and recovery.
            // Drain the previous generation before opening any native models.
            await preempt?()
            await beginAudioWork?()
            let outcome = await runner.run(job, stop: stop) { sink.yield(($0, eventUptimeMs?())) }
            await endAudioWork?()
            sink.finish()
            return outcome
        }
    }

    /// Follows the job to its end, writes its outcome, clears `active` and tells the outcome. These steps run on every
    /// path, so the queue never waits on a job that ended.
    func runOne(_ current: Active) async {
        let outcome = await current.run?.value ?? .failed(.unknown)
        await current.events?.value
        var handOver: HandOver?
        await lock.run {
            let recorded = await record(current, outcome)
            handOver = recorded.handOver
            if unresolvedSystemStops.contains(current.noteID), await parts.jobs.job(current.noteID)?.state != .running {
                unresolvedSystemStops.remove(current.noteID)
            }
            // The jobs first: while `active` is set, Trash reads the job from it, and after, from `state.jobs`.
            await refresh()
            // A stop that came while the job was handed over (a Stop, the system's, Recently Deleted) is for this
            // job, whose run is over: the hand-over is undone, so no new run starts against it. Until `active` is
            // cleared below, with no suspension after this check, every stop still reaches `current.stop`.
            if let undone = handOver, current.stop.request != nil {
                await undo(undone)
                handOver = nil
                await mirror(current.noteID)
                await refresh()
            }
            active = nil
            setRunning(nil)
            parts.progress?.end()
            // Schedule post-transcription compression only after `active` is cleared so the compression worker
            // cannot observe `active?.noteID == noteID` during `await refresh()` and bail out early.
            if let compressNoteID = recorded.compressNoteID {
                schedulePostTranscriptionCompression(compressNoteID, drainGeneration: current.drainGeneration)
            }
        }
        current.finished.signal()
        // A job handed to another recognizer has not ended: its result is announced when that run ends.
        if handOver == nil { await announce(current, outcome) }
    }

    func apply(_ event: JobEvent, to current: Active, receivedAt: Int64? = nil) {
        guard active === current, let running = state.running, running.noteID == current.noteID else { return }
        // Failed outcomes may still be stopped during fallback hand-over. Only a sealed success wins admission.
        switch event {
        case .ended(.done), .ended(.adoptPending): current.hasSealedOutcome = true
        case .stopping: current.hasAcknowledgedStop = true
        default: break
        }
        let updated = running.applying(event)
        setRunning(updated)
        parts.progress?.apply(event, receivedAt: receivedAt)
        let fraction = parts.progress?.fraction(for: current.noteID) ?? updated.fraction
        backgroundProgress.completedUnitCount = Int64(((fraction ?? 0) * 100).rounded())
        if case .checkpointed(let doneMs) = event {
            Task {
                await lock.run {
                    guard active === current else { return }
                    await write { try await $0.transition(current.noteID, now: self.parts.clock.now) { $0.doneMs = doneMs } }
                    await refresh()
                }
            }
        }
    }

    /// Enqueues a note whose uncompressed `capture.caf` was preserved for Stop-time checkpoint reuse
    /// onto the bounded (serial, max concurrency = 1) background compression worker. Inspection and
    /// M4A export run asynchronously one note at a time with dedicated `BackgroundRunner` protection
    /// per export; expiration cancels the active export cleanly. Atomic swap updates `note.audioFilename`
    /// only after verified M4A export; leaves `capture.caf` (and any surviving `audio.m4a` on duration
    /// mismatch) untouched if inspection or compression fails, a new job starts, the note is trashed,
    /// or audio is in use.
    func schedulePostTranscriptionCompression(_ noteID: UUID, drainGeneration: UInt64? = nil) {
        guard parts.audio != nil else { return }
        if let drainGeneration, drainGeneration <= drainCompressionSuppressedGeneration {
            return
        }
        guard activeCompressionNoteID != noteID,
              !pendingCompressionQueue.contains(where: { $0.noteID == noteID }) else { return }
        pendingCompressionQueue.append(PendingCompression(noteID: noteID, drainGeneration: drainGeneration))
        startCompressionWorkerIfNeeded()
    }

    private func startCompressionWorkerIfNeeded() {
        guard compressionWorkerTask == nil, let audio = parts.audio, !pendingCompressionQueue.isEmpty else { return }
        compressionWorkerTask = Task { [weak self] in
            defer {
                self?.compressionWorkerTask = nil
                self?.activeCompressionNoteID = nil
                self?.activeCompressionCancel = nil
                self?.activeCompressionCancelled = false
                if self?.hasPendingOrActiveCompressions == false {
                    self?.wakeCompressionWait()
                }
            }
            while let self, !self.pendingCompressionQueue.isEmpty {
                let item = self.pendingCompressionQueue.removeFirst()
                if let generation = item.drainGeneration,
                   generation <= self.drainCompressionSuppressedGeneration {
                    continue
                }
                self.activeCompressionNoteID = item.noteID
                self.activeCompressionCancel = nil
                self.activeCompressionCancelled = false
                await self.compressPreservedCAFIfNeeded(item.noteID, audio: audio, drainGeneration: item.drainGeneration)
                self.activeCompressionNoteID = nil
                self.activeCompressionCancel = nil
                self.activeCompressionCancelled = false
            }
        }
    }

    private static func removeItemOffMain(_ url: URL) async {
        await Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: url)
        }.value
    }

    /// Verifies that an exported M4A did not silently truncate the source CAF beyond normal AAC framing tolerance.
    /// Rejects non-finite/non-positive durations or any M4A shorter than the CAF by more than `min(0.5 s, max(0.05 s, 1%))`.
    nonisolated static func isCompressedDurationAcceptable(source: TimeInterval, compressed: TimeInterval) -> Bool {
        guard source.isFinite, source > 0, compressed.isFinite, compressed > 0 else { return false }
        return compressed + AudioSummary.durationTolerance(for: source) >= source
    }

    /// Whether a note's preserved `capture.caf` may be compressed to `audio.m4a` and swapped in place.
    /// Never eligible when `originalAudioFilename == audio.m4a`, so an original M4A file is never overwritten.
    nonisolated static func isEligibleForPostTranscriptionCompression(_ note: Note) -> Bool {
        note.audioFilename == RecordingController.captureFilename
            && note.originalAudioFilename != RecordingController.compressedFilename
            && note.audio == .plain
            && note.trashedAt == nil
    }

    private func compressPreservedCAFIfNeeded(_ noteID: UUID, audio: any AudioProcessing, drainGeneration: UInt64?) async {
        let isSuppressed: @MainActor () -> Bool = {
            self.activeCompressionCancelled
                || (drainGeneration.map { $0 <= self.drainCompressionSuppressedGeneration } ?? false)
        }
        guard !isSuppressed(),
              active?.noteID != noteID,
              !trashed.contains(noteID), !trashing.contains(noteID),
              parts.audioLeases?.isLeased(noteID) != true,
              parts.isAudioInUse?(noteID) != true,
              await parts.jobs.job(noteID) == nil,
              let note = await parts.notes.note(noteID),
              !isSuppressed(),
              Self.isEligibleForPostTranscriptionCompression(note) else { return }
        let capture = parts.notes.audioURL(for: note)
        let directory = capture.deletingLastPathComponent()
        let compressed = directory.appendingPathComponent(RecordingController.compressedFilename)
        let persistedDuration = note.duration

        // Stage 1: Inspect the source CAF once off `@MainActor` and verify its duration matches the
        // persisted `note.duration` within framing tolerance. If `audio.m4a` already exists at the
        // destination, allow replacing a conclusively empty (0-byte) file after validating the CAF,
        // but for any non-empty existing `audio.m4a` inspect it too and bail out on any inspection
        // error (never treating an inconclusive read/decoder failure as permission to delete or
        // overwrite it) or if it is longer than the source CAF.
        let inspectTask: Task<AudioSummary?, Never> = Task.detached(priority: .utility) {
            guard !Task.isCancelled, FileManager.default.fileExists(atPath: capture.path) else { return nil }
            guard let source = try? await audio.inspect(capture),
                  !Task.isCancelled,
                  AudioSummary.isDurationConsistent(source.duration, withPersisted: persistedDuration) else {
                return nil
            }
            if FileManager.default.fileExists(atPath: compressed.path) {
                let values = try? compressed.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                let isEmptyFile = values?.isRegularFile == true && values?.fileSize == 0
                if !isEmptyFile {
                    guard let existing = try? await audio.inspect(compressed),
                          !Task.isCancelled else {
                        return nil
                    }
                    if existing.duration.isFinite, existing.duration > 0,
                       !AudioSummary.isDurationConsistent(source.duration, withPersisted: existing.duration) {
                        return nil
                    }
                }
            }
            return source
        }
        activeCompressionCancel = { [weak self] in
            self?.activeCompressionCancelled = true
            inspectTask.cancel()
        }
        if isSuppressed() {
            inspectTask.cancel()
        }
        let source: AudioSummary? = await withTaskCancellationHandler {
            await inspectTask.value
        } onCancel: {
            inspectTask.cancel()
        }
        activeCompressionCancel = nil
        guard let source, !isSuppressed(), !inspectTask.isCancelled else { return }

        // Re-check eligibility and persisted cancellation on `@MainActor` after inspection before
        // acquiring background time or touching disk.
        guard !isSuppressed(),
              active?.noteID != noteID,
              !trashed.contains(noteID), !trashing.contains(noteID),
              parts.audioLeases?.isLeased(noteID) != true,
              parts.isAudioInUse?(noteID) != true,
              await parts.jobs.job(noteID) == nil,
              let refreshedNote = await parts.notes.note(noteID),
              !isSuppressed(),
              Self.isEligibleForPostTranscriptionCompression(refreshedNote),
              AudioSummary.isDurationConsistent(source.duration, withPersisted: refreshedNote.duration) else { return }

        // Stage 2: Acquire dedicated background time before spawning the detached export so the token
        // is guaranteed active when `audio.compress` begins, and reuse `source` without re-inspecting.
        let background = parts.background
        let token = background.begin(title: "Compressing audio") { [weak self] in
            self?.activeCompressionCancelled = true
            self?.activeCompressionCancel?()
        }
        defer {
            activeCompressionCancel = nil
            background.end(token)
        }
        guard !isSuppressed() else { return }

        let refreshedDuration = refreshedNote.duration
        let tempCompressed = directory.appendingPathComponent(
            "\(RecordingController.compressedTempPrefix)\(UUID().uuidString)\(RecordingController.compressedTempSuffix)"
        )
        let work: Task<AudioSummary?, Never> = Task.detached(priority: .utility) {
            guard !Task.isCancelled, FileManager.default.fileExists(atPath: capture.path) else { return nil }
            do {
                try Task.checkCancellation()
                try await audio.compress(capture, to: tempCompressed)
                try Task.checkCancellation()
                let fileSize = (try? tempCompressed.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                guard fileSize > 0 else {
                    try? FileManager.default.removeItem(at: tempCompressed)
                    return nil
                }
                let candidate = try await audio.inspect(tempCompressed)
                try Task.checkCancellation()
                guard Self.isCompressedDurationAcceptable(source: source.duration, compressed: candidate.duration),
                      AudioSummary.isDurationConsistent(candidate.duration, withPersisted: refreshedDuration) else {
                    try? FileManager.default.removeItem(at: tempCompressed)
                    return nil
                }
                return candidate
            } catch {
                try? FileManager.default.removeItem(at: tempCompressed)
                return nil
            }
        }
        activeCompressionCancel = { [weak self] in
            self?.activeCompressionCancelled = true
            work.cancel()
        }
        if isSuppressed() {
            work.cancel()
        }
        let stored: AudioSummary? = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        guard let stored, !isSuppressed(), !work.isCancelled else {
            await Self.removeItemOffMain(tempCompressed)
            return
        }

        enum PublicationCleanup {
            case removeCapture(AudioSourceLeases.Token?)
            case removeTemp(AudioSourceLeases.Token?)
            case removeCompressed(AudioSourceLeases.Token?)
            case releaseOnly(AudioSourceLeases.Token?)
        }

        // Serialize metadata publication with queue transitions under `lock`, while holding the exclusive
        // `audioLeases` writer reservation across atomic replacement, publication, AND off-main deletion below.
        let cleanup: PublicationCleanup = await lock.run {
            let writerLease: AudioSourceLeases.Token?
            if let leases = parts.audioLeases {
                guard let token = leases.tryAcquireWriter(noteID) else {
                    return .removeTemp(nil)
                }
                writerLease = token
            } else {
                writerLease = nil
            }

            guard !Task.isCancelled,
                  !isSuppressed(),
                  !work.isCancelled,
                  active?.noteID != noteID,
                  !trashed.contains(noteID),
                  !trashing.contains(noteID),
                  parts.isAudioInUse?(noteID) != true,
                  await parts.jobs.job(noteID) == nil,
                  let currentNote = await parts.notes.note(noteID),
                  !Task.isCancelled,
                  !isSuppressed(),
                  !work.isCancelled,
                  active?.noteID != noteID,
                  !trashed.contains(noteID),
                  !trashing.contains(noteID),
                  parts.isAudioInUse?(noteID) != true,
                  Self.isEligibleForPostTranscriptionCompression(currentNote),
                  AudioSummary.isDurationConsistent(stored.duration, withPersisted: currentNote.duration) else {
                return .removeTemp(writerLease)
            }

            // Perform existence check, atomic replacement/move, and failure temp cleanup off `@MainActor`
            // while holding both `lock` and `writerLease` through metadata publication below.
            enum ReplacementOutcome: Sendable {
                case replaced(hadExistingCompressed: Bool)
                case failed
            }
            let replacement: ReplacementOutcome = await Task.detached(priority: .utility) {
                let fileManager = FileManager.default
                let hadExistingCompressed = fileManager.fileExists(atPath: compressed.path)
                do {
                    if hadExistingCompressed {
                        _ = try fileManager.replaceItemAt(compressed, withItemAt: tempCompressed)
                    } else {
                        try fileManager.moveItem(at: tempCompressed, to: compressed)
                    }
                    return .replaced(hadExistingCompressed: hadExistingCompressed)
                } catch {
                    try? fileManager.removeItem(at: tempCompressed)
                    return .failed
                }
            }.value

            guard case .replaced(let hadExistingCompressed) = replacement else {
                return .releaseOnly(writerLease)
            }

            guard !Task.isCancelled,
                  !isSuppressed(),
                  !work.isCancelled,
                  active?.noteID != noteID,
                  !trashed.contains(noteID),
                  !trashing.contains(noteID),
                  parts.isAudioInUse?(noteID) != true else {
                return hadExistingCompressed ? .releaseOnly(writerLease) : .removeCompressed(writerLease)
            }

            do {
                let swapped = Mutex(false)
                try await parts.notes.mutate(noteID) { note in
                    guard Self.isEligibleForPostTranscriptionCompression(note),
                          AudioSummary.isDurationConsistent(stored.duration, withPersisted: note.duration) else { return }
                    note.audioFilename = RecordingController.compressedFilename
                    note.duration = stored.duration
                    swapped.withLock { $0 = true }
                }
                if swapped.withLock({ $0 }) {
                    return .removeCapture(writerLease)
                } else {
                    return hadExistingCompressed ? .releaseOnly(writerLease) : .removeCompressed(writerLease)
                }
            } catch {
                return hadExistingCompressed ? .releaseOnly(writerLease) : .removeCompressed(writerLease)
            }
        }

        // Perform potentially large file unlinks off `@MainActor` and outside the queue lock, while
        // retaining `writerLease` until the unlink finishes so no reader can race with deletion.
        switch cleanup {
        case .removeCapture(let writerLease):
            defer { writerLease?.release() }
            await Self.removeItemOffMain(capture)
        case .removeTemp(let writerLease):
            defer { writerLease?.release() }
            await Self.removeItemOffMain(tempCompressed)
        case .removeCompressed(let writerLease):
            defer { writerLease?.release() }
            await Self.removeItemOffMain(compressed)
        case .releaseOnly(let writerLease):
            writerLease?.release()
        }
    }

    /// A job queued again for another recognizer instead of failing: the job and the failure it would have had.
    struct HandOver {
        let job: Job
        let failure: JobFailure
    }

    /// Writes the job for `outcome`; runs inside the serial section. Returns the hand-over when the job was queued
    /// again for another recognizer instead of failing (`fallBack`), and any note ID eligible for post-transcription
    /// compression once `active` is cleared.
    @discardableResult
    func record(_ current: Active, _ outcome: JobOutcome) async -> (handOver: HandOver?, compressNoteID: UUID?) {
        let id = current.noteID
        // One read: the mode does not change between the checks below.
        let cancel = current.cancel
        let sealed = outcome == .done || outcome == .adoptPending
        if cancel == .discard, !sealed {
            await discardWork(id)
            await mirror(id)
            return (nil, nil)
        }
        if cancel == .restore, Self.isStop(outcome) {
            if case .saved = await parts.checkpoints.status(of: id) {
                await markPaused(id, .user)
            } else {
                await write { try await $0.remove(id) }
            }
            await mirror(id)
            return (nil, nil)
        }
        switch outcome {
        case .done, .adoptPending:
            await write { try await $0.remove(id) }
            await mirror(id, clearingFailure: true)
            let compressNoteID: UUID?
            if current.job.kind != .speakersOnly,
               let note = await parts.notes.note(id),
               Self.isEligibleForPostTranscriptionCompression(note) {
                compressNoteID = id
            } else {
                compressNoteID = nil
            }
            return (nil, compressNoteID)
        case .paused(let reason):
            await markPaused(id, reason)
        case .failed(let failure):
            if let handOver = await fallBack(current, after: failure) {
                await mirror(id)
                return (handOver, nil)
            }
            await markFailed(id, failure)
            await endFallback(current.job)
        case .downloadFailed(let download):
            await markFailed(id, .download(download.error))
            await endFallback(current.job)
        case .needsConsent:
            await write { try await $0.transition(id, now: self.parts.clock.now) { $0.state = .needsConsent; $0.pauseReason = nil; $0.failure = nil } }
        case .cancelled:
            await markPaused(id, cancel == .keep ? .user : .interrupted)
        }
        await mirror(id)
        return (nil, nil)
    }

    /// A run that its recognizer could not hold in memory or could not load goes back to the front of the queue for
    /// the recognizer `Parts.fallbackRecognizer` names, from the start. Only a run that leaves nothing behind is handed
    /// over: another recognizer cannot continue saved progress, and discarding `work/` would take the draft's
    /// speaker names and merges with it, so a run with either fails as it is and keeps them for Try again. Nothing
    /// is deleted here. A job already asked to stop is not handed over either; a stop that comes later, while the
    /// fallback is chosen or the job is written, makes `runOne` undo the hand-over. Nil when the job fails as it is.
    func fallBack(_ current: Active, after failure: JobFailure) async -> HandOver? {
        let id = current.noteID
        guard RecognizerFallback.applies(to: failure), current.cancel == nil, current.stop.request == nil,
              let job = await parts.jobs.job(id), job.kind != .speakersOnly,
              await !parts.checkpoints.holdsDraft(id),
              let recognizer = await parts.fallbackRecognizer?(job, failure), recognizer != job.recognizer
        else { return nil }
        let queued = await write {
            try await $0.transition(id, now: self.parts.clock.now) { job in
                job.state = .queued; job.recognizer = recognizer; job.failure = nil; job.pauseReason = nil
                job.doneMs = 0; job.totalMs = nil; job.words = 0
            }
        }
        guard (queued ?? nil)?.state == .queued else { return nil }
        // The reason stays on the note, so the notice is there after the other recognizer's run and a relaunch.
        await setFallbackFailure(id, failure)
        log.notice("A \(job.recognizer ?? "legacy", privacy: .public) run ended with \(failure.code, privacy: .public); queued again for \(recognizer, privacy: .public)")
        return HandOver(job: job, failure: failure)
    }

    /// Takes a hand-over back: the job fails as its own run ended, with the recognizer and the numbers it had.
    func undo(_ handOver: HandOver) async {
        await write {
            try await $0.transition(handOver.job.noteID, now: self.parts.clock.now) { job in
                job.recognizer = handOver.job.recognizer
                job.doneMs = handOver.job.doneMs; job.totalMs = handOver.job.totalMs; job.words = handOver.job.words
                job.state = .failed; job.failure = handOver.failure; job.pauseReason = nil
            }
        }
        await setFallbackFailure(handOver.job.noteID, nil)
        log.notice("A stop came while \(handOver.job.noteID) was handed to another recognizer; the job failed as its run ended")
    }

    /// Writes why another recognizer took the note's job (`Note.fallbackFailure`), or nil when none did; no write when
    /// the note already says so.
    func setFallbackFailure(_ noteID: UUID, _ failure: JobFailure?) async {
        guard let note = await parts.notes.note(noteID), note.fallbackFailure != failure else { return }
        do { try await parts.notes.mutate(noteID) { $0.fallbackFailure = failure } } catch {
            log.error("Cannot save why another recognizer took \(noteID): \(String(describing: error))")
        }
    }

    /// A transcription of the note failed, or a new one begins: no transcript of a hand-over will follow, or the
    /// next one is not its. A speakers-only job changes no words, so the note keeps what it says.
    func endFallback(_ job: Job) async {
        if job.kind != .speakersOnly { await setFallbackFailure(job.noteID, nil) }
    }

    static func isStop(_ outcome: JobOutcome) -> Bool {
        switch outcome {
        case .paused, .cancelled: true
        default: false
        }
    }


    /// iOS takes the background time back, or the person pressed Stop in the system's progress: the running job
    /// learns of it and the `system` hold is stored before this returns, and its job shows as paused by the system at
    /// once. The returned steps (the job stored as paused by the system and, while Zirmeto is hidden, the notification
    /// that tells it) may not run before iOS suspends or kills Zirmeto; the launch repair then reads the stored hold
    /// and pauses the job by the system itself.
    @discardableResult
    public func systemStop() -> Task<Void, Never>? {
        suppressDrainCompressions()
        let current = active
        current?.stop.stop(.pause(.system))
        setHold(.system)
        systemStops += 1
        guard let current else { return nil }
        // Registered before anything can run: an activation that sees the hold also sees that its pause is pending.
        let id = UUID()
        let write = Task {
            await lock.run {
                // Only while it still runs: an outcome written meanwhile stays.
                if active === current, await parts.jobs.job(current.noteID)?.state == .running {
                    await markPaused(current.noteID, .system)
                    await mirror(current.noteID)
                    await refresh()
                }
                // Still stored as running, by this run or by one whose outcome could not be stored: the stop is not
                // resolved until an outcome is. A new run of the same note is running for its own reasons.
                if active === current || active?.noteID != current.noteID,
                   await parts.jobs.job(current.noteID)?.state == .running {
                    unresolvedSystemStops.insert(current.noteID)
                }
                systemStopWrites[id] = nil
            }
        }
        systemStopWrites[id] = write
        return Task {
            await write.value
            await notifyHidden(current.noteID, current.title, .pausedBySystem)
        }
    }
}
