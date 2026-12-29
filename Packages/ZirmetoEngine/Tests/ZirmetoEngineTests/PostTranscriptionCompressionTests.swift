import Foundation
import Synchronization
import Testing
import ZirmetoCore
import ZirmetoEngine
import ZirmetoEngineTesting
import ZirmetoNotebook

/// Deterministic tests for post-transcription background M4A compression of `capture.caf`
/// files preserved for Stop-time checkpoint reuse.
@MainActor @Suite(.serialized) struct PostTranscriptionCompressionTests {
    private struct TestError: Error {}

    private final class StepGate: Sendable {
        private let state = Mutex<(permits: Int, waiters: [CheckedContinuation<Void, Never>])>((0, []))

        func wait() async {
            await withCheckedContinuation { continuation in
                let shouldResume = state.withLock { s -> Bool in
                    if s.permits > 0 {
                        s.permits -= 1
                        return true
                    }
                    s.waiters.append(continuation)
                    return false
                }
                if shouldResume { continuation.resume() }
            }
        }

        func releaseOne() {
            let waiter = state.withLock { s -> CheckedContinuation<Void, Never>? in
                if !s.waiters.isEmpty {
                    return s.waiters.removeFirst()
                }
                s.permits += 1
                return nil
            }
            waiter?.resume()
        }
    }

    private final class ScriptedAudio: AudioProcessing, @unchecked Sendable {
        var failCompress = false
        var failInspect = false
        private let _compressCallCount = Mutex(0)
        var compressCallCount: Int { _compressCallCount.withLock { $0 } }
        private let _captureInspectCallCount = Mutex(0)
        var captureInspectCallCount: Int { _captureInspectCallCount.withLock { $0 } }
        private let _activeCompressions = Mutex(0)
        var activeCompressions: Int { _activeCompressions.withLock { $0 } }
        private let _maxConcurrentCompressions = Mutex(0)
        var maxConcurrentCompressions: Int { _maxConcurrentCompressions.withLock { $0 } }
        private let _compressCancelledCount = Mutex(0)
        var compressCancelledCount: Int { _compressCancelledCount.withLock { $0 } }
        var sourceDuration: TimeInterval = 12.0
        var compressedDuration: TimeInterval = 12.5
        /// Duration reported for a pre-existing `audio.m4a` on disk (not written by `compress`).
        /// When nil, pre-existing leftover `audio.m4a` files fail inspection like corrupt/partial exports.
        var existingM4ADuration: TimeInterval?
        var onInspectCaptureStarted: (@Sendable () -> Void)?
        var inspectStepGate: StepGate?
        var onCompressStarted: (@Sendable () -> Void)?
        var onCompressCancelled: (@Sendable () -> Void)?
        var compressGate: AsyncStream<Void>?
        var compressStepGate: StepGate?

        func inspect(_ url: URL) async throws -> AudioSummary {
            if url.lastPathComponent == RecordingController.captureFilename {
                _captureInspectCallCount.withLock { $0 += 1 }
                onInspectCaptureStarted?()
                if let inspectStepGate {
                    await inspectStepGate.wait()
                }
            }
            if failInspect { throw TestError() }
            if url.lastPathComponent == RecordingController.captureFilename {
                return AudioSummary(duration: sourceDuration, waveform: [0.5])
            }
            if let data = try? Data(contentsOf: url), data == Data("m4a-bytes".utf8) {
                return AudioSummary(duration: compressedDuration, waveform: [0.5])
            }
            if let existingM4ADuration {
                return AudioSummary(duration: existingM4ADuration, waveform: [0.5])
            }
            throw TestError()
        }

        func compress(_ source: URL, to destination: URL) async throws {
            _compressCallCount.withLock { $0 += 1 }
            let current = _activeCompressions.withLock { count -> Int in
                count += 1
                return count
            }
            _maxConcurrentCompressions.withLock { peak in
                if current > peak { peak = current }
            }
            defer { _activeCompressions.withLock { $0 -= 1 } }
            let onCancelled = onCompressCancelled
            try await withTaskCancellationHandler {
                onCompressStarted?()
                if let compressGate {
                    for await _ in compressGate { break }
                }
                if let compressStepGate {
                    await compressStepGate.wait()
                }
                try Task.checkCancellation()
                if failCompress {
                    try? Data("partial".utf8).write(to: destination)
                    throw TestError()
                }
                try Data("m4a-bytes".utf8).write(to: destination)
            } onCancel: {
                self._compressCancelledCount.withLock { $0 += 1 }
                onCancelled?()
            }
        }

        func decodeOpus(_ source: URL, to destination: URL) async throws {}
        func encodeOpus(_ source: URL, to destination: URL) async throws {}
    }

    private final class GatedNotePersisting: NotePersisting, @unchecked Sendable {
        private let base: NoteRepository
        private let onSwapSave: @Sendable () -> Void
        private let allowSwapSave: DispatchSemaphore

        var root: URL { base.root }

        init(base: NoteRepository, onSwapSave: @escaping @Sendable () -> Void, allowSwapSave: DispatchSemaphore) {
            self.base = base
            self.onSwapSave = onSwapSave
            self.allowSwapSave = allowSwapSave
        }

        func load() throws -> LoadReport { try base.load() }

        func save(_ note: Note) throws {
            if note.audioFilename == RecordingController.compressedFilename {
                onSwapSave()
                allowSwapSave.wait()
            }
            try base.save(note)
        }

        func delete(_ id: UUID) throws { try base.delete(id) }
    }

    private func makeCoordinator(
        root: URL,
        audio: any AudioProcessing,
        background: FakeBackgroundRunner = FakeBackgroundRunner(),
        persistence: (any NotePersisting)? = nil,
        audioLeases: AudioSourceLeases? = nil,
        settings: SettingsStore? = nil,
        isAudioInUse: @escaping @MainActor @Sendable (UUID) -> Bool = { _ in false }
    ) throws -> (
        notes: NoteStore,
        runner: FakeJobRunner,
        coordinator: TranscriptionCoordinator
    ) {
        let notes = NoteStore(persistence: try persistence ?? NoteRepository(root: root))
        let jobs = JobStore(repository: JobRepository(root: root))
        let runner = FakeJobRunner()
        let clock = FakeClock()
        let resolvedSettings: SettingsStore
        if let settings {
            resolvedSettings = settings
        } else {
            let defaults = UserDefaults(suiteName: "PostTranscriptionCompressionTests.\(UUID().uuidString)")!
            let created = SettingsStore(defaults: defaults, clock: clock)
            created.modelsConsentAt = clock.now
            resolvedSettings = created
        }
        let parts = TranscriptionCoordinator.Parts(
            jobs: jobs,
            notes: notes,
            runner: runner,
            checkpoints: FakeCheckpoints(),
            consent: ModelConsent { _, _ in true },
            notifier: FakeNotifier(),
            background: background,
            clock: clock,
            audio: audio,
            audioLeases: audioLeases,
            isAudioInUse: isAudioInUse
        )
        let coordinator = TranscriptionCoordinator(parts, settings: resolvedSettings)
        return (notes, runner, coordinator)
    }

    private func createPreservedCAFNote(in notes: NoteStore, root: URL) async throws -> (UUID, URL, URL) {
        var note = Note(title: "Preserved CAF", audioFilename: RecordingController.captureFilename)
        note.duration = 12.0
        note.status = .audioOnly
        try await notes.create(note)
        let dir = notes.directory(for: note.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let cafURL = dir.appendingPathComponent(RecordingController.captureFilename)
        let m4aURL = dir.appendingPathComponent(RecordingController.compressedFilename)
        try Data("caf-pcm".utf8).write(to: cafURL)
        return (note.id, cafURL, m4aURL)
    }

    @Test func preservedCAFCompressesToM4AAfterTranscriptionCompletes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("post-compress-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let audio = ScriptedAudio()
        let (notes, runner, coordinator) = try makeCoordinator(root: root, audio: audio)
        _ = try await notes.load()
        try await coordinator.reconcileOnStart()

        let (id, cafURL, m4aURL) = try await createPreservedCAFNote(in: notes, root: root)
        #expect(await coordinator.transcribe(id) == .queued(changed: true))
        while runner.runs.isEmpty { await Task.yield() }
        runner.runs[0].finish(.done)
        await coordinator.awaitIdle()
        await coordinator.awaitPostTranscriptionCompressions()

        let updated = try #require(await notes.note(id))
        #expect(updated.audioFilename == RecordingController.compressedFilename)
        #expect(updated.duration == 12.5)
        #expect(FileManager.default.fileExists(atPath: m4aURL.path))
        #expect(!FileManager.default.fileExists(atPath: cafURL.path))
    }

    @Test func failedCompressionLeavesPreservedCAFTouchedAndCleansPartialM4A() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("post-compress-fail-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let audio = ScriptedAudio()
        audio.failCompress = true
        let (notes, runner, coordinator) = try makeCoordinator(root: root, audio: audio)
        _ = try await notes.load()
        try await coordinator.reconcileOnStart()

        let (id, cafURL, m4aURL) = try await createPreservedCAFNote(in: notes, root: root)
        #expect(await coordinator.transcribe(id) == .queued(changed: true))
        while runner.runs.isEmpty { await Task.yield() }
        runner.runs[0].finish(.done)
        await coordinator.awaitIdle()
        await coordinator.awaitPostTranscriptionCompressions()

        let updated = try #require(await notes.note(id))
        #expect(updated.audioFilename == RecordingController.captureFilename)
        #expect(updated.duration == 12.0)
        #expect(FileManager.default.fileExists(atPath: cafURL.path))
        #expect(!FileManager.default.fileExists(atPath: m4aURL.path))
    }

    @Test func audioInUseSkipsSwappingPreservedCAF() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("post-compress-inuse-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let audio = ScriptedAudio()
        let (notes, runner, coordinator) = try makeCoordinator(root: root, audio: audio, isAudioInUse: { _ in true })
        _ = try await notes.load()
        try await coordinator.reconcileOnStart()

        let (id, cafURL, m4aURL) = try await createPreservedCAFNote(in: notes, root: root)
        #expect(await coordinator.transcribe(id) == .queued(changed: true))
        while runner.runs.isEmpty { await Task.yield() }
        runner.runs[0].finish(.done)
        await coordinator.awaitIdle()
        await coordinator.awaitPostTranscriptionCompressions()

        let updated = try #require(await notes.note(id))
        #expect(updated.audioFilename == RecordingController.captureFilename)
        #expect(FileManager.default.fileExists(atPath: cafURL.path))
        #expect(!FileManager.default.fileExists(atPath: m4aURL.path))
    }

    /// Event-gated regression test: an export acquires an `AudioSourceLeases` reader lease and resolves `capture.caf`,
    /// pauses before opening/encoding the file while post-transcription compression runs to completion, and then
    /// resumes encoding. Compression must not delete `capture.caf` or swap `note.audioFilename` while leased.
    @Test func activeExportLeasePreventsCompressionSwapUntilExportFinishes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("post-compress-export-lease-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let audioLeases = AudioSourceLeases()
        let audio = ScriptedAudio()
        let (notes, runner, coordinator) = try makeCoordinator(
            root: root,
            audio: audio,
            audioLeases: audioLeases
        )
        _ = try await notes.load()
        try await coordinator.reconcileOnStart()

        let (id, cafURL, m4aURL) = try await createPreservedCAFNote(in: notes, root: root)

        let (resolvedStream, resolvedCont) = AsyncStream<Void>.makeStream()
        let (proceedStream, proceedCont) = AsyncStream<Void>.makeStream()

        // Start a simulated export that acquires the per-note lease before resolving `capture.caf`,
        // pauses after URL resolution, and only reads `capture.caf` once `proceedStream` fires.
        let exportTask = Task<Data, Error> {
            try await audioLeases.withLease(id) {
                let note = try #require(await notes.note(id))
                let sourceURL = notes.audioURL(for: note)
                resolvedCont.yield()
                resolvedCont.finish()
                for await _ in proceedStream { break }
                return try Data(contentsOf: sourceURL)
            }
        }

        // Wait until the export has acquired its lease and resolved `capture.caf`.
        for await _ in resolvedStream { break }

        // Complete transcription and run post-transcription compression to completion while export is paused.
        #expect(await coordinator.transcribe(id) == .queued(changed: true))
        while runner.runs.isEmpty { await Task.yield() }
        runner.runs[0].finish(.done)
        await coordinator.awaitIdle()
        await coordinator.awaitPostTranscriptionCompressions()

        // Compression must have skipped swapping/deleting `capture.caf` and cleaned up any temp `audio.m4a`.
        let duringExport = try #require(await notes.note(id))
        #expect(duringExport.audioFilename == RecordingController.captureFilename)
        #expect(FileManager.default.fileExists(atPath: cafURL.path))
        #expect(!FileManager.default.fileExists(atPath: m4aURL.path))

        // Release the export gate: export must read `capture.caf` cleanly and succeed.
        proceedCont.yield()
        proceedCont.finish()
        let exportedBytes = try await exportTask.value
        #expect(exportedBytes == Data("caf-pcm".utf8))
        #expect(!audioLeases.isLeased(id), "lease is released once export finishes")
    }

    /// Event-gated regression test: an export starts while compression holds the exclusive writer reservation
    /// during `notes.mutate` publication. The export must wait until publication and `capture.caf` deletion finish,
    /// then resolve and read the newly published `audio.m4a` cleanly.
    @Test func exportStartedDuringPublicationWaitsAndResolvesCompressedM4A() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("post-compress-pub-race-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (enteredPublishStream, enteredPublishCont) = AsyncStream<Void>.makeStream()
        let allowSwapSave = DispatchSemaphore(value: 0)
        let gatedPersistence = GatedNotePersisting(
            base: try NoteRepository(root: root),
            onSwapSave: {
                enteredPublishCont.yield()
                enteredPublishCont.finish()
            },
            allowSwapSave: allowSwapSave
        )
        let audioLeases = AudioSourceLeases()
        let audio = ScriptedAudio()
        let (notes, runner, coordinator) = try makeCoordinator(
            root: root,
            audio: audio,
            persistence: gatedPersistence,
            audioLeases: audioLeases
        )
        _ = try await notes.load()
        try await coordinator.reconcileOnStart()

        let (id, cafURL, m4aURL) = try await createPreservedCAFNote(in: notes, root: root)
        #expect(await coordinator.transcribe(id) == .queued(changed: true))
        while runner.runs.isEmpty { await Task.yield() }
        runner.runs[0].finish(.done)

        // Wait until compression holds the exclusive writer reservation and is paused inside `notes.mutate`.
        for await _ in enteredPublishStream { break }
        #expect(audioLeases.isLeased(id), "writer reservation must be active during publication")

        // Start an export during publication: it must wait on `audioLeases.withLease(id)` before resolving any URL.
        let exportTask = Task<(filename: String, bytes: Data), Error> {
            try await audioLeases.withLease(id) {
                let note = try #require(await notes.note(id))
                let sourceURL = notes.audioURL(for: note)
                return (note.audioFilename, try Data(contentsOf: sourceURL))
            }
        }
        while audioLeases.waitingReaderCount(for: id) == 0 { await Task.yield() }

        // Release publication: compression finishes saving `audio.m4a`, deletes `capture.caf`, and releases writer lease.
        allowSwapSave.signal()
        await coordinator.awaitIdle()
        await coordinator.awaitPostTranscriptionCompressions()

        // The waiting export must wake up, resolve `audio.m4a`, and read its bytes cleanly.
        let exported = try await exportTask.value
        #expect(exported.filename == RecordingController.compressedFilename)
        #expect(exported.bytes == Data("m4a-bytes".utf8))
        #expect(FileManager.default.fileExists(atPath: m4aURL.path))
        #expect(!FileManager.default.fileExists(atPath: cafURL.path))
        #expect(!audioLeases.isLeased(id))
    }

    @Test func truncatedM4AIsRejectedAndPreservedCAFSurvives() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("post-compress-truncated-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let audio = ScriptedAudio()
        audio.sourceDuration = 12.0
        audio.compressedDuration = 6.0 // Readable M4A, but truncated to half of the source CAF!
        let (notes, runner, coordinator) = try makeCoordinator(root: root, audio: audio)
        _ = try await notes.load()
        try await coordinator.reconcileOnStart()

        let (id, cafURL, m4aURL) = try await createPreservedCAFNote(in: notes, root: root)
        #expect(await coordinator.transcribe(id) == .queued(changed: true))
        while runner.runs.isEmpty { await Task.yield() }
        runner.runs[0].finish(.done)
        await coordinator.awaitIdle()
        await coordinator.awaitPostTranscriptionCompressions()

        let updated = try #require(await notes.note(id))
        #expect(updated.audioFilename == RecordingController.captureFilename, "truncated M4A must never replace capture.caf")
        #expect(updated.duration == 12.0)
        #expect(FileManager.default.fileExists(atPath: cafURL.path), "original capture.caf must survive untouched")
        #expect(!FileManager.default.fileExists(atPath: m4aURL.path), "truncated M4A must be deleted")
    }

    @Test func backgroundTokenIsHeldAcrossPostTranscriptionCompressionAndReleasedOnCompletion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("post-compress-bg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (startedStream, startedCont) = AsyncStream<Void>.makeStream()
        let (gateStream, gateCont) = AsyncStream<Void>.makeStream()
        let audio = ScriptedAudio()
        audio.onCompressStarted = {
            startedCont.yield()
            startedCont.finish()
        }
        audio.compressGate = gateStream

        let background = FakeBackgroundRunner()
        let (notes, runner, coordinator) = try makeCoordinator(root: root, audio: audio, background: background)
        _ = try await notes.load()
        try await coordinator.reconcileOnStart()

        let (id, cafURL, m4aURL) = try await createPreservedCAFNote(in: notes, root: root)
        #expect(await coordinator.transcribe(id) == .queued(changed: true))
        while runner.runs.isEmpty { await Task.yield() }
        runner.runs[0].finish(.done)

        // Wait until post-transcription compression has started off-main.
        for await _ in startedStream { break }
        #expect(background.activeCount == 2, "drain and compression background tokens must remain active during compression")
        #expect(coordinator.isDraining, "drain loop must not end its background token before compression completes")

        gateCont.yield()
        gateCont.finish()
        await coordinator.awaitIdle()
        await coordinator.awaitPostTranscriptionCompressions()

        #expect(background.activeCount == 0, "all background tokens must be released after compression finishes")
        #expect(background.endedCount == background.begunCount)
        let updated = try #require(await notes.note(id))
        #expect(updated.audioFilename == RecordingController.compressedFilename)
        #expect(FileManager.default.fileExists(atPath: m4aURL.path))
        #expect(!FileManager.default.fileExists(atPath: cafURL.path))
    }

    @Test func backgroundExpirationCancelsPostTranscriptionCompressionAndPreservesCAF() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("post-compress-expire-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (startedStream, startedCont) = AsyncStream<Void>.makeStream()
        let (cancelledStream, cancelledCont) = AsyncStream<Void>.makeStream()
        let (gateStream, gateCont) = AsyncStream<Void>.makeStream()
        let audio = ScriptedAudio()
        audio.onCompressStarted = {
            startedCont.yield()
            startedCont.finish()
        }
        audio.onCompressCancelled = {
            cancelledCont.yield()
            cancelledCont.finish()
        }
        audio.compressGate = gateStream

        let background = FakeBackgroundRunner()
        let (notes, runner, coordinator) = try makeCoordinator(root: root, audio: audio, background: background)
        _ = try await notes.load()
        try await coordinator.reconcileOnStart()

        let (id, cafURL, m4aURL) = try await createPreservedCAFNote(in: notes, root: root)
        #expect(await coordinator.transcribe(id) == .queued(changed: true))
        while runner.runs.isEmpty { await Task.yield() }
        runner.runs[0].finish(.done)

        for await _ in startedStream { break }
        while coordinator.state.running != nil { await Task.yield() }
        #expect(background.activeCount == 2)

        background.expireAll()
        #expect(background.activeCount == 0)
        #expect(coordinator.state.hold == nil, "expiration during compression must not persist a system hold")
        // Require real task cancellation to propagate into `Task.detached` before releasing the gate.
        for await _ in cancelledStream { break }
        gateCont.yield()
        gateCont.finish()
        await coordinator.awaitIdle()
        await coordinator.awaitPostTranscriptionCompressions()

        let updated = try #require(await notes.note(id))
        #expect(updated.audioFilename == RecordingController.captureFilename, "expired compression must preserve capture.caf")
        #expect(FileManager.default.fileExists(atPath: cafURL.path))
        #expect(!FileManager.default.fileExists(atPath: m4aURL.path))
    }

    /// Regression test: expiring the drain background token during post-transcription compression
    /// (independently of the compression token) cancels compression without calling `systemStop()` or
    /// persisting a `.system` queue hold, so subsequent recordings on iOS 26 drain without manual intervention.
    @Test func drainTokenExpirationDuringCompressionCancelsCompressionWithoutSystemHold() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("post-compress-drain-expire-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (startedStream, startedCont) = AsyncStream<Void>.makeStream()
        let (cancelledStream, cancelledCont) = AsyncStream<Void>.makeStream()
        let (gateStream, gateCont) = AsyncStream<Void>.makeStream()
        let audio = ScriptedAudio()
        audio.onCompressStarted = {
            startedCont.yield()
            startedCont.finish()
        }
        audio.onCompressCancelled = {
            cancelledCont.yield()
            cancelledCont.finish()
        }
        audio.compressGate = gateStream

        let clock = FakeClock()
        let defaults = UserDefaults(suiteName: "PostTranscriptionCompressionTests.\(UUID().uuidString)")!
        let settings = SettingsStore(defaults: defaults, clock: clock)
        settings.modelsConsentAt = clock.now
        let background = FakeBackgroundRunner()
        let (notes, runner, coordinator) = try makeCoordinator(
            root: root,
            audio: audio,
            background: background,
            settings: settings
        )
        _ = try await notes.load()
        try await coordinator.reconcileOnStart()

        let (firstID, firstCAF, firstM4A) = try await createPreservedCAFNote(in: notes, root: root)
        #expect(await coordinator.transcribe(firstID) == .queued(changed: true))
        while runner.runs.isEmpty { await Task.yield() }
        runner.runs[0].finish(.done)

        // Wait until transcription has finished and post-transcription compression is running.
        for await _ in startedStream { break }
        while coordinator.state.running != nil { await Task.yield() }
        #expect(background.activeCount == 2)

        let drainToken = try #require(background.titles.first { $0.value != "Compressing audio" }?.key)
        let compressionToken = try #require(background.titles.first { $0.value == "Compressing audio" }?.key)
        #expect(drainToken != compressionToken)

        // Expire ONLY the drain token, leaving the compression token untouched.
        background.expire(drainToken)
        #expect(background.activeCount == 1, "only the drain token should end when expired independently")
        #expect(background.titles[compressionToken] == "Compressing audio")
        #expect(settings.queueHold == nil, "drain expiration during compression must not persist a system hold")
        #expect(coordinator.state.hold == nil)

        // Require real task cancellation to propagate into `Task.detached` before releasing the gate.
        for await _ in cancelledStream { break }
        gateCont.yield()
        gateCont.finish()
        await coordinator.awaitIdle()
        await coordinator.awaitPostTranscriptionCompressions()

        #expect(background.activeCount == 0)
        #expect(settings.queueHold == nil)
        #expect(coordinator.state.hold == nil)
        let firstUpdated = try #require(await notes.note(firstID))
        #expect(firstUpdated.audioFilename == RecordingController.captureFilename)
        #expect(FileManager.default.fileExists(atPath: firstCAF.path))
        #expect(!FileManager.default.fileExists(atPath: firstM4A.path))

        // On iOS 26 activation does not clear a `.system` hold; verify a subsequent recording runs immediately.
        #expect(await coordinator.resumeSystemPause(onActivationOf: .iOS26).isEmpty)
        #expect(settings.queueHold == nil)

        audio.onCompressStarted = nil
        audio.onCompressCancelled = nil
        audio.compressGate = nil
        let (secondID, _, _) = try await createPreservedCAFNote(in: notes, root: root)
        #expect(await coordinator.transcribe(secondID) == .queued(changed: true))
        while runner.runs.count < 2 { await Task.yield() }
        #expect(runner.runs[1].noteID == secondID)
        runner.runs[1].finish(.done)
        await coordinator.awaitIdle()
        await coordinator.awaitPostTranscriptionCompressions()
    }

    /// Regression test: expiring the dedicated compression background token independently (without expiring
    /// the drain token) cancels the `Task.detached` export via real task cancellation and preserves `capture.caf`.
    @Test func compressionTokenExpirationIndependentlyCancelsExportAndPreservesCAF() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("post-compress-token-expire-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (startedStream, startedCont) = AsyncStream<Void>.makeStream()
        let (cancelledStream, cancelledCont) = AsyncStream<Void>.makeStream()
        let (gateStream, gateCont) = AsyncStream<Void>.makeStream()
        let audio = ScriptedAudio()
        audio.onCompressStarted = {
            startedCont.yield()
            startedCont.finish()
        }
        audio.onCompressCancelled = {
            cancelledCont.yield()
            cancelledCont.finish()
        }
        audio.compressGate = gateStream

        let background = FakeBackgroundRunner()
        let (notes, runner, coordinator) = try makeCoordinator(root: root, audio: audio, background: background)
        _ = try await notes.load()
        try await coordinator.reconcileOnStart()

        let (id, cafURL, m4aURL) = try await createPreservedCAFNote(in: notes, root: root)
        #expect(await coordinator.transcribe(id) == .queued(changed: true))
        while runner.runs.isEmpty { await Task.yield() }
        runner.runs[0].finish(.done)

        for await _ in startedStream { break }
        while coordinator.state.running != nil { await Task.yield() }
        #expect(background.activeCount == 2)

        let drainToken = try #require(background.titles.first { $0.value != "Compressing audio" }?.key)
        let compressionToken = try #require(background.titles.first { $0.value == "Compressing audio" }?.key)
        #expect(drainToken != compressionToken)

        // Expire ONLY the dedicated compression token, leaving the drain token untouched.
        background.expire(compressionToken)
        #expect(background.activeCount == 1, "only the compression token should end when expired independently")
        #expect(background.titles[drainToken] != nil)
        #expect(coordinator.state.hold == nil)

        // Require the dedicated token's expiration handler to propagate real task cancellation into `Task.detached`.
        for await _ in cancelledStream { break }
        gateCont.yield()
        gateCont.finish()
        await coordinator.awaitIdle()
        await coordinator.awaitPostTranscriptionCompressions()

        #expect(background.activeCount == 0)
        #expect(coordinator.state.hold == nil)
        let updated = try #require(await notes.note(id))
        #expect(updated.audioFilename == RecordingController.captureFilename, "expired compression token must preserve capture.caf")
        #expect(FileManager.default.fileExists(atPath: cafURL.path))
        #expect(!FileManager.default.fileExists(atPath: m4aURL.path))
    }

    /// Event-gated regression test: while `drainLoop` is waiting for a post-transcription compression to finish,
    /// recording work is unblocked and a newly queued transcription immediately interrupts the wait and starts
    /// running before the first compression finishes, without cancelling the in-flight compression.
    @Test func newTranscriptionStartsBeforeInFlightCompressionFinishes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("post-compress-interrupt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (startedStream, startedCont) = AsyncStream<Void>.makeStream()
        let (gateStream, gateCont) = AsyncStream<Void>.makeStream()
        let audio = ScriptedAudio()
        audio.onCompressStarted = {
            startedCont.yield()
            startedCont.finish()
        }
        audio.compressGate = gateStream

        let background = FakeBackgroundRunner()
        let (notes, runner, coordinator) = try makeCoordinator(root: root, audio: audio, background: background)
        var blockedStates = [Bool]()
        coordinator.onRecordingWorkBlocked = { blockedStates.append($0) }
        _ = try await notes.load()
        try await coordinator.reconcileOnStart()

        let (firstID, firstCAF, firstM4A) = try await createPreservedCAFNote(in: notes, root: root)
        let (secondID, secondCAF, secondM4A) = try await createPreservedCAFNote(in: notes, root: root)

        #expect(await coordinator.transcribe(firstID) == .queued(changed: true))
        while runner.runs.isEmpty { await Task.yield() }
        #expect(blockedStates == [true])
        runner.runs[0].finish(.done)

        // Wait until first note's compression is in-flight (blocked at gate) and recording work is unblocked.
        for await _ in startedStream { break }
        while coordinator.state.running != nil { await Task.yield() }
        while blockedStates.last != false { await Task.yield() }
        #expect(background.activeCount == 2, "drain and first compression tokens must both be active")

        // Enqueue a second transcription while the first compression is still blocked at its gate.
        #expect(await coordinator.transcribe(secondID) == .queued(changed: true))
        while runner.runs.count < 2 { await Task.yield() }
        #expect(runner.runs[1].noteID == secondID, "second transcription must start before first compression finishes")
        #expect(blockedStates.last == true, "recording work must be re-blocked when second transcription starts")
        #expect(audio.compressCancelledCount == 0, "interrupting drain wait must not cancel the in-flight compression")
        #expect(background.activeCount == 2, "first compression must retain its dedicated background token while second job runs")
        #expect(FileManager.default.fileExists(atPath: firstCAF.path))
        #expect(!FileManager.default.fileExists(atPath: firstM4A.path))

        // Let both the first compression and the second transcription (plus its compression) complete cleanly.
        audio.onCompressStarted = nil
        audio.onCompressCancelled = nil
        audio.compressGate = nil
        gateCont.yield()
        gateCont.finish()
        runner.runs[1].finish(.done)
        await coordinator.awaitIdle()
        await coordinator.awaitPostTranscriptionCompressions()

        #expect(background.activeCount == 0)
        #expect(blockedStates.last == false)
        let firstUpdated = try #require(await notes.note(firstID))
        let secondUpdated = try #require(await notes.note(secondID))
        #expect(firstUpdated.audioFilename == RecordingController.compressedFilename)
        #expect(secondUpdated.audioFilename == RecordingController.compressedFilename)
        #expect(FileManager.default.fileExists(atPath: firstM4A.path))
        #expect(!FileManager.default.fileExists(atPath: firstCAF.path))
        #expect(FileManager.default.fileExists(atPath: secondM4A.path))
        #expect(!FileManager.default.fileExists(atPath: secondCAF.path))
    }

    @Test func launchRecoveryCleansOrphanedM4AAndCompressesStrandedCAFWithBackgroundProtection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("launch-recover-caf-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (startedStream, startedCont) = AsyncStream<Void>.makeStream()
        let (gateStream, gateCont) = AsyncStream<Void>.makeStream()
        let audio = ScriptedAudio()
        audio.existingM4ADuration = 6.0
        audio.onCompressStarted = {
            startedCont.yield()
            startedCont.finish()
        }
        audio.compressGate = gateStream

        let background = FakeBackgroundRunner()
        let (notes, _, coordinator) = try makeCoordinator(root: root, audio: audio, background: background)
        _ = try await notes.load()

        // Completed note stranded on capture.caf with a readable shorter leftover audio.m4a beside it.
        var note = Note(title: "Stranded CAF", audioFilename: RecordingController.captureFilename)
        note.duration = 12.0
        note.status = .ready
        note.transcript = [TranscriptSegment(text: "Hello world", start: 0, end: 2)]
        try await notes.create(note)
        let dir = notes.directory(for: note.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let cafURL = dir.appendingPathComponent(RecordingController.captureFilename)
        let m4aURL = dir.appendingPathComponent(RecordingController.compressedFilename)
        try Data("caf-pcm".utf8).write(to: cafURL)
        try Data("partial-short-m4a".utf8).write(to: m4aURL)

        try await coordinator.reconcileOnStart()
        for await _ in startedStream { break }

        #expect(try Data(contentsOf: m4aURL) == Data("partial-short-m4a".utf8),
                "export must target a temporary file and leave existing audio.m4a untouched until atomic swap")
        #expect(background.activeCount == 1, "launch-recovered compression must hold a dedicated background token")

        gateCont.yield()
        gateCont.finish()
        await coordinator.awaitPostTranscriptionCompressions()

        #expect(background.activeCount == 0)
        #expect(background.endedCount == 1)
        let updated = try #require(await notes.note(note.id))
        #expect(updated.audioFilename == RecordingController.compressedFilename)
        #expect(updated.duration == 12.5)
        #expect(try Data(contentsOf: m4aURL) == Data("m4a-bytes".utf8))
        #expect(!FileManager.default.fileExists(atPath: cafURL.path))
    }

    @Test func launchRecoveryNeverDeletesValidFinalizedM4AWhenLeftoverCAFExists() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("launch-keep-m4a-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let audio = ScriptedAudio()
        let background = FakeBackgroundRunner()
        let (notes, _, coordinator) = try makeCoordinator(root: root, audio: audio, background: background)
        _ = try await notes.load()

        var note = Note(title: "Finalized M4A", audioFilename: RecordingController.compressedFilename)
        note.duration = 12.5
        note.status = .ready
        note.transcript = [TranscriptSegment(text: "Already swapped", start: 0, end: 2)]
        try await notes.create(note)
        let dir = notes.directory(for: note.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let cafURL = dir.appendingPathComponent(RecordingController.captureFilename)
        let m4aURL = dir.appendingPathComponent(RecordingController.compressedFilename)
        try Data("leftover-caf".utf8).write(to: cafURL)
        try Data("valid-m4a".utf8).write(to: m4aURL)

        try await coordinator.reconcileOnStart()
        await coordinator.awaitPostTranscriptionCompressions()

        #expect(background.begunCount == 0, "finalized M4A note must not schedule compression")
        let updated = try #require(await notes.note(note.id))
        #expect(updated.audioFilename == RecordingController.compressedFilename)
        #expect(try Data(contentsOf: m4aURL) == Data("valid-m4a".utf8), "valid finalized audio.m4a must never be deleted")
    }

    @Test func launchRecoverySkipsStrandedCAFWhenJobPendingOrCAFMissing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("launch-skip-caf-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let audio = ScriptedAudio()
        let background = FakeBackgroundRunner()
        let (notes, _, coordinator) = try makeCoordinator(root: root, audio: audio, background: background)
        _ = try await notes.load()

        // 1. Note with a paused job in jobs.json: must keep capture.caf untouched for checkpoint resume.
        let (pendingID, pendingCAF, pendingM4A) = try await createPreservedCAFNote(in: notes, root: root)
        try JobRepository(root: root).save([
            Job(noteID: pendingID, seq: 1, kind: .transcribe, state: .paused, pauseReason: .user, enqueuedAt: Date()),
        ])

        // 2. Note pointing at capture.caf whose capture.caf is missing, with only audio.m4a on disk: must never delete audio.m4a.
        var missingCAFNote = Note(title: "Missing CAF", audioFilename: RecordingController.captureFilename)
        missingCAFNote.duration = 12.0
        missingCAFNote.status = .ready
        try await notes.create(missingCAFNote)
        let missingDir = notes.directory(for: missingCAFNote.id)
        try FileManager.default.createDirectory(at: missingDir, withIntermediateDirectories: true)
        let survivingM4A = missingDir.appendingPathComponent(RecordingController.compressedFilename)
        try Data("only-surviving-m4a".utf8).write(to: survivingM4A)

        // Run both launch recovery stages in production order (AppGraph: recoverInterrupted -> reconcileOnStart).
        let recovery = CaptureRecovery(audio: audio, repairer: FakeCaptureRepairer(), clock: FakeClock(),
                                       recoveredTitle: { _ in "Recovered" })
        await recovery.recover(in: notes, activeNoteID: nil)
        try await coordinator.reconcileOnStart()
        await coordinator.awaitPostTranscriptionCompressions()

        #expect(background.begunCount == 0)
        let pending = try #require(await notes.note(pendingID))
        #expect(pending.audioFilename == RecordingController.captureFilename)
        #expect(FileManager.default.fileExists(atPath: pendingCAF.path))
        #expect(!FileManager.default.fileExists(atPath: pendingM4A.path))
        #expect(try Data(contentsOf: survivingM4A) == Data("only-surviving-m4a".utf8), "audio.m4a must never be deleted when capture.caf is missing")
    }

    /// Regression test: a note whose `originalAudioFilename` is `audio.m4a` must never have its original
    /// `audio.m4a` deleted or overwritten by launch recovery or post-transcription compression even when
    /// `capture.caf` exists on disk.
    @Test func originalM4ABytesSurviveRecoveryAndPostTranscriptionWhenOriginalAudioFilenameIsM4A() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("keep-original-m4a-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let audio = ScriptedAudio()
        let background = FakeBackgroundRunner()
        let (notes, runner, coordinator) = try makeCoordinator(root: root, audio: audio, background: background)
        _ = try await notes.load()

        var note = Note(title: "Imported Original M4A", audioFilename: RecordingController.captureFilename)
        note.originalAudioFilename = RecordingController.compressedFilename
        note.duration = 12.0
        note.status = .ready
        try await notes.create(note)
        let dir = notes.directory(for: note.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let cafURL = dir.appendingPathComponent(RecordingController.captureFilename)
        let m4aURL = dir.appendingPathComponent(RecordingController.compressedFilename)
        let originalM4ABytes = Data("original-imported-m4a-bytes".utf8)
        try Data("caf-pcm".utf8).write(to: cafURL)
        try originalM4ABytes.write(to: m4aURL)

        // Stage 1: production launch order (CaptureRecovery -> reconcileOnStart) must not schedule compression or overwrite audio.m4a.
        let recovery = CaptureRecovery(audio: audio, repairer: FakeCaptureRepairer(), clock: FakeClock(),
                                       recoveredTitle: { _ in "Recovered" })
        await recovery.recover(in: notes, activeNoteID: nil)
        try await coordinator.reconcileOnStart()
        await coordinator.awaitPostTranscriptionCompressions()

        #expect(background.begunCount == 0, "notes with originalAudioFilename == audio.m4a must not schedule launch compression")
        #expect(try Data(contentsOf: m4aURL) == originalM4ABytes)
        #expect(FileManager.default.fileExists(atPath: cafURL.path))

        // Stage 2: post-transcription completion must also reject compression and preserve exact original bytes.
        #expect(await coordinator.transcribe(note.id) == .queued(changed: true))
        while runner.runs.isEmpty { await Task.yield() }
        runner.runs[0].finish(.done)
        await coordinator.awaitIdle()
        await coordinator.awaitPostTranscriptionCompressions()

        let updated = try #require(await notes.note(note.id))
        #expect(updated.audioFilename == RecordingController.captureFilename)
        #expect(updated.originalAudioFilename == RecordingController.compressedFilename)
        #expect(try Data(contentsOf: m4aURL) == originalM4ABytes, "original audio.m4a bytes must survive untouched")
        #expect(FileManager.default.fileExists(atPath: cafURL.path))
    }

    /// Regression test: if `audio.inspect(capture)` throws or returns a non-positive/non-finite duration during
    /// post-transcription compression, any existing `audio.m4a` beside `capture.caf` must survive untouched.
    @Test(arguments: [true, false])
    func failedOrInvalidSourceInspectionNeverDeletesExistingM4A(_ throwOnInspect: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("post-compress-bad-source-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let audio = ScriptedAudio()
        if throwOnInspect {
            audio.failInspect = true
        } else {
            audio.sourceDuration = 0
        }

        let (notes, runner, coordinator) = try makeCoordinator(root: root, audio: audio)
        _ = try await notes.load()
        try await coordinator.reconcileOnStart()

        let (id, cafURL, m4aURL) = try await createPreservedCAFNote(in: notes, root: root)
        let survivingM4ABytes = Data("existing-surviving-m4a".utf8)
        try survivingM4ABytes.write(to: m4aURL)

        #expect(await coordinator.transcribe(id) == .queued(changed: true))
        while runner.runs.isEmpty { await Task.yield() }
        runner.runs[0].finish(.done)
        await coordinator.awaitIdle()
        await coordinator.awaitPostTranscriptionCompressions()

        #expect(audio.compressCallCount == 0, "compression must not start when source CAF inspection fails or has invalid duration")
        let updated = try #require(await notes.note(id))
        #expect(updated.audioFilename == RecordingController.captureFilename)
        #expect(FileManager.default.fileExists(atPath: cafURL.path))
        #expect(try Data(contentsOf: m4aURL) == survivingM4ABytes, "existing audio.m4a must never be deleted on failed source inspection")
    }

    /// Regression test (Major 1): a 30-minute note (`duration == 1800`) with a surviving 30-minute `audio.m4a`
    /// and a truncated but readable 10-second `capture.caf` must preserve both files, the original `audio.m4a`
    /// bytes, and `note.duration` across both launch recovery stages (`CaptureRecovery.recover` -> `reconcileOnStart`).
    @Test func truncatedCAFNeverDeletesSurvivingM4AOrOverwritesDurationAcrossBothLaunchStages() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("truncated-caf-30m-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let audio = ScriptedAudio()
        audio.sourceDuration = 10.0
        audio.compressedDuration = 1800.0
        let background = FakeBackgroundRunner()
        let (notes, _, coordinator) = try makeCoordinator(root: root, audio: audio, background: background)
        _ = try await notes.load()

        var note = Note(title: "Thirty Minute Meeting", audioFilename: RecordingController.captureFilename)
        note.duration = 1800.0
        note.status = .ready
        note.transcript = [TranscriptSegment(text: "Complete 30-minute transcript", start: 0, end: 1800)]
        try await notes.create(note)
        let dir = notes.directory(for: note.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let cafURL = dir.appendingPathComponent(RecordingController.captureFilename)
        let m4aURL = dir.appendingPathComponent(RecordingController.compressedFilename)
        let truncatedCAFBytes = Data("truncated-10s-caf".utf8)
        let survivingM4ABytes = Data("complete-30-minute-m4a".utf8)
        try truncatedCAFBytes.write(to: cafURL)
        try survivingM4ABytes.write(to: m4aURL)

        // Run both launch recovery stages in production order.
        let recovery = CaptureRecovery(audio: audio, repairer: FakeCaptureRepairer(), clock: FakeClock(),
                                       recoveredTitle: { _ in "Recovered" })
        await recovery.recover(in: notes, activeNoteID: nil)
        try await coordinator.reconcileOnStart()
        await coordinator.awaitPostTranscriptionCompressions()

        #expect(audio.compressCallCount == 0, "truncated CAF must never be compressed over surviving M4A")
        #expect(background.begunCount == 0, "truncated CAF must not acquire compression background time")
        #expect(try Data(contentsOf: cafURL) == truncatedCAFBytes, "truncated capture.caf must be preserved on duration mismatch")
        #expect(try Data(contentsOf: m4aURL) == survivingM4ABytes, "surviving 30-minute audio.m4a bytes must remain untouched")
        let updated = try #require(await notes.note(note.id))
        #expect(updated.audioFilename == RecordingController.captureFilename)
        #expect(updated.duration == 1800.0, "persisted 30-minute duration must not be overwritten")
    }

    /// Event-gated regression test (Major 2): a blocked `inspect(capture)` must NOT delay `CaptureRecovery.recover`
    /// OR `reconcileOnStart()` from returning and signaling recording readiness even when leftover `audio.m4a` files
    /// exist beside stranded CAFs; multiple stranded recordings must be inspected/compressed sequentially with max
    /// concurrent exports == 1, each stranded `capture.caf` must be inspected only once across both launch stages +
    /// compression, and leftover `audio.m4a` files must be cleanly replaced once the bounded worker finishes.
    @Test func launchRecoveryDoesNotBlockReadinessAndBoundsConcurrentExportsToOne() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("launch-bounded-recovery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (inspectStartedStream, inspectStartedCont) = AsyncStream<Void>.makeStream()
        let (compressStartedStream, compressStartedCont) = AsyncStream<Void>.makeStream()
        let inspectGate = StepGate()
        let compressGate = StepGate()

        let audio = ScriptedAudio()
        audio.existingM4ADuration = 6.0
        audio.onInspectCaptureStarted = { inspectStartedCont.yield() }
        audio.inspectStepGate = inspectGate
        audio.onCompressStarted = { compressStartedCont.yield() }
        audio.compressStepGate = compressGate

        let background = FakeBackgroundRunner()
        let (notes, _, coordinator) = try makeCoordinator(root: root, audio: audio, background: background)
        _ = try await notes.load()

        var noteInfos: [(id: UUID, caf: URL, m4a: URL)] = []
        for idx in 1...3 {
            var note = Note(title: "Stranded \(idx)",
                            createdAt: Date(timeIntervalSince1970: TimeInterval(1_000 + idx)),
                            audioFilename: RecordingController.captureFilename)
            note.duration = 12.0
            note.status = .ready
            try await notes.create(note)
            let dir = notes.directory(for: note.id)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let cafURL = dir.appendingPathComponent(RecordingController.captureFilename)
            let m4aURL = dir.appendingPathComponent(RecordingController.compressedFilename)
            try Data("caf-\(idx)".utf8).write(to: cafURL)
            try Data("leftover-partial-m4a-\(idx)".utf8).write(to: m4aURL)
            noteInfos.append((note.id, cafURL, m4aURL))
        }

        // (a) Both launch stages (`CaptureRecovery.recover` -> `reconcileOnStart()`) must return immediately
        // and mark readiness while `inspect(capture)` is blocked, even with leftover `audio.m4a` files present.
        let recovery = CaptureRecovery(audio: audio, repairer: FakeCaptureRepairer(), clock: FakeClock(),
                                       recoveredTitle: { _ in "Recovered" })
        await recovery.recover(in: notes, activeNoteID: nil)
        #expect(audio.captureInspectCallCount == 0, "CaptureRecovery.recover must defer eligible stranded CAF inspection")
        for (idx, info) in noteInfos.enumerated() {
            #expect(try Data(contentsOf: info.m4a) == Data("leftover-partial-m4a-\(idx + 1)".utf8),
                    "CaptureRecovery.recover must defer leftover M4A cleanup to the bounded worker")
        }

        try await coordinator.reconcileOnStart()
        #expect(coordinator.isReady, "recording readiness must not wait for stranded CAF inspection")
        #expect(audio.compressCallCount == 0, "no export may start while first inspection is blocked")

        // Confirm the background recovery worker actually entered `inspect(capture)` and is blocked at `inspectGate`.
        var inspectIter = inspectStartedStream.makeAsyncIterator()
        _ = await inspectIter.next()
        #expect(audio.captureInspectCallCount == 1, "bounded serial worker must inspect only one stranded CAF at a time")
        #expect(audio.compressCallCount == 0)

        // (b) Release inspections for all 3 stranded notes and verify exports run strictly serially (max concurrency == 1).
        audio.inspectStepGate = nil
        inspectGate.releaseOne()

        var compressIter = compressStartedStream.makeAsyncIterator()
        for expectedStarted in 1...3 {
            _ = await compressIter.next()
            for _ in 0..<5 { await Task.yield() }
            #expect(audio.activeCompressions == 1, "at most one export may run concurrently")
            #expect(audio.maxConcurrentCompressions == 1, "concurrent exports must stay bounded at 1")
            #expect(audio.compressCallCount == expectedStarted)
            compressGate.releaseOne()
        }

        await coordinator.awaitPostTranscriptionCompressions()

        // (c) & (d) Each `capture.caf` inspected once across both launch stages + compression, and leftover M4As replaced.
        #expect(audio.activeCompressions == 0)
        #expect(audio.maxConcurrentCompressions == 1)
        #expect(audio.compressCallCount == 3)
        #expect(audio.captureInspectCallCount == 3, "each stranded capture.caf must be inspected only once across both launch stages")
        #expect(background.activeCount == 0)
        #expect(background.endedCount == 3)
        for info in noteInfos {
            let updated = try #require(await notes.note(info.id))
            #expect(updated.audioFilename == RecordingController.compressedFilename)
            #expect(try Data(contentsOf: info.m4a) == Data("m4a-bytes".utf8), "leftover audio.m4a must be cleanly replaced")
            #expect(!FileManager.default.fileExists(atPath: info.caf.path))
        }
    }

    /// End-to-end regression test (Blocker): when `note.json` is missing or corrupt and a note folder holds
    /// both a readable but truncated `capture.caf` (10 s) and a complete `audio.m4a` (1800 s), running the full
    /// launch sequence (`CaptureRecovery.rebuild` -> `CaptureRecovery.recover` -> `reconcileOnStart`) must
    /// inspect both candidates, rebuild pointing at the longer valid `audio.m4a`, and preserve its bytes and
    /// duration without compressing or overwriting it.
    @Test(arguments: [false, true])
    func rebuildRecoveryAndReconciliationPreserveCompleteM4AOverTruncatedCAF(_ corruptMetadata: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rebuild-truncated-caf-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let repository = try NoteRepository(root: root)
        let id = UUID()
        let folder = repository.directory(for: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if corruptMetadata {
            try Data("{corrupt-json".utf8).write(to: folder.appendingPathComponent(NoteRepository.metadataFilename))
        }
        let cafURL = folder.appendingPathComponent(RecordingController.captureFilename)
        let m4aURL = folder.appendingPathComponent(RecordingController.compressedFilename)
        let truncatedCAFBytes = Data("truncated-10s-caf".utf8)
        let completeM4ABytes = Data("complete-30-minute-m4a".utf8)
        try truncatedCAFBytes.write(to: cafURL)
        try completeM4ABytes.write(to: m4aURL)

        let audio = ScriptedAudio()
        audio.sourceDuration = 10.0
        audio.existingM4ADuration = 1800.0
        let recovery = CaptureRecovery(audio: audio, repairer: FakeCaptureRepairer(), clock: FakeClock(),
                                       recoveredTitle: { _ in "Recovered" })

        let background = FakeBackgroundRunner()
        let (notes, _, coordinator) = try makeCoordinator(root: root, audio: audio, background: background)

        // Stage 1: As at launch, read the notes, then rebuild the missing/corrupt note.json.
        _ = try await notes.load()
        let rebuilt = await recovery.rebuild(in: notes)
        #expect(rebuilt.map(\.noteID) == [id])
        #expect(rebuilt.first?.duration == 1800.0, "rebuild must derive duration from the longer valid audio.m4a")

        // Stage 2 & 3: Run CaptureRecovery.recover, then reconcileOnStart + compression worker.
        await recovery.recover(in: notes, activeNoteID: nil)
        try await coordinator.reconcileOnStart()
        await coordinator.awaitPostTranscriptionCompressions()

        #expect(audio.compressCallCount == 0, "truncated CAF must never overwrite complete M4A")
        #expect(background.begunCount == 0, "no compression background token should be acquired")
        let note = try #require(await notes.note(id))
        #expect(note.audioFilename == RecordingController.compressedFilename)
        #expect(note.audio == .plain)
        #expect(note.duration == 1800.0)
        #expect(try Data(contentsOf: m4aURL) == completeM4ABytes, "complete 30-minute audio.m4a bytes must survive untouched")
    }

    /// Defense-in-depth regression test: even if a note's persisted metadata already points at a 10 s
    /// `capture.caf` with `duration == 10.0`, reconciliation/compression must not delete or overwrite a longer
    /// readable `audio.m4a` (1800 s) sitting beside it.
    @Test func compressionNeverDeletesLongerValidExistingM4AEvenWhenPersistedDurationMatchesTruncatedCAF() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("longer-m4a-guard-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let audio = ScriptedAudio()
        audio.sourceDuration = 10.0
        audio.existingM4ADuration = 1800.0
        let background = FakeBackgroundRunner()
        let (notes, _, coordinator) = try makeCoordinator(root: root, audio: audio, background: background)
        _ = try await notes.load()

        var note = Note(title: "Short Metadata", audioFilename: RecordingController.captureFilename)
        note.duration = 10.0
        note.status = .ready
        try await notes.create(note)
        let dir = notes.directory(for: note.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let cafURL = dir.appendingPathComponent(RecordingController.captureFilename)
        let m4aURL = dir.appendingPathComponent(RecordingController.compressedFilename)
        let completeM4ABytes = Data("complete-30-minute-m4a".utf8)
        try Data("truncated-10s-caf".utf8).write(to: cafURL)
        try completeM4ABytes.write(to: m4aURL)

        try await coordinator.reconcileOnStart()
        await coordinator.awaitPostTranscriptionCompressions()

        #expect(audio.compressCallCount == 0)
        #expect(background.begunCount == 0)
        #expect(try Data(contentsOf: m4aURL) == completeM4ABytes, "longer valid audio.m4a must never be deleted")
        let updated = try #require(await notes.note(note.id))
        #expect(updated.audioFilename == RecordingController.captureFilename)
    }

    /// Deterministic gated regression test (Major): expiring the drain background token while the compression
    /// worker is in source inspection must persist cancellation across phases so that even if inspection
    /// finishes concurrently with a valid result, no replacement compression token is acquired and no export starts.
    @Test func drainTokenExpirationDuringInspectionPreventsExportAndReplacementToken() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("drain-expire-inspect-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (inspectStartedStream, inspectStartedCont) = AsyncStream<Void>.makeStream()
        let inspectGate = StepGate()
        let audio = ScriptedAudio()
        audio.onInspectCaptureStarted = {
            inspectStartedCont.yield()
            inspectStartedCont.finish()
        }
        audio.inspectStepGate = inspectGate

        let background = FakeBackgroundRunner()
        let (notes, runner, coordinator) = try makeCoordinator(root: root, audio: audio, background: background)
        _ = try await notes.load()
        try await coordinator.reconcileOnStart()

        let (id, cafURL, m4aURL) = try await createPreservedCAFNote(in: notes, root: root)
        #expect(await coordinator.transcribe(id) == .queued(changed: true))
        while runner.runs.isEmpty { await Task.yield() }
        runner.runs[0].finish(.done)

        // Wait until transcription has finished and compression worker is blocked inside source inspection.
        for await _ in inspectStartedStream { break }
        while coordinator.state.running != nil { await Task.yield() }
        #expect(background.begunCount == 1, "only the drain background token should exist during source inspection")
        #expect(background.activeCount == 1)

        let drainToken = try #require(background.titles.first?.key)
        background.expire(drainToken)
        #expect(background.activeCount == 0)
        #expect(coordinator.state.hold == nil, "drain expiration during compression inspection must not persist a system hold")

        // Release inspection so it returns a valid AudioSummary concurrently after drain expiration.
        inspectGate.releaseOne()
        await coordinator.awaitIdle()
        await coordinator.awaitPostTranscriptionCompressions()

        #expect(audio.compressCallCount == 0, "no export may start after drain expired during inspection")
        #expect(background.begunCount == 1, "no replacement compression background token may be acquired after drain expiration")
        #expect(background.activeCount == 0)
        #expect(coordinator.state.hold == nil)
        let updated = try #require(await notes.note(id))
        #expect(updated.audioFilename == RecordingController.captureFilename)
        #expect(FileManager.default.fileExists(atPath: cafURL.path))
        #expect(!FileManager.default.fileExists(atPath: m4aURL.path))
    }

    /// Deterministic gated two-note regression test (Major): in a multi-note drain where note A has finished
    /// transcribing and is blocked in source inspection while note B is actively transcribing, expiring the
    /// drain background token must cancel A's compression as well as calling `systemStop()` for B so that
    /// even if A's inspection finishes concurrently, no replacement compression token is acquired and no export starts.
    @Test func drainTokenExpirationDuringInspectionWhileSecondNoteTranscribesPreventsExportAndReplacementToken() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("drain-expire-two-note-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (inspectStartedStream, inspectStartedCont) = AsyncStream<Void>.makeStream()
        let inspectGate = StepGate()
        let audio = ScriptedAudio()
        audio.onInspectCaptureStarted = {
            inspectStartedCont.yield()
            inspectStartedCont.finish()
        }
        audio.inspectStepGate = inspectGate

        let background = FakeBackgroundRunner()
        let (notes, runner, coordinator) = try makeCoordinator(root: root, audio: audio, background: background)
        _ = try await notes.load()
        try await coordinator.reconcileOnStart()

        let (firstID, firstCAF, firstM4A) = try await createPreservedCAFNote(in: notes, root: root)
        let (secondID, secondCAF, secondM4A) = try await createPreservedCAFNote(in: notes, root: root)

        #expect(await coordinator.transcribe(firstID) == .queued(changed: true))
        #expect(await coordinator.transcribe(secondID) == .queued(changed: true))
        while runner.runs.isEmpty { await Task.yield() }
        #expect(runner.runs[0].noteID == firstID)
        runner.runs[0].finish(.done)

        // Wait until note A's compression worker is blocked in source inspection AND note B is actively transcribing.
        for await _ in inspectStartedStream { break }
        while runner.runs.count < 2 { await Task.yield() }
        while coordinator.state.running?.noteID != secondID { await Task.yield() }
        let secondRun = runner.runs[1]
        secondRun.pauseOnStop = false
        #expect(secondRun.noteID == secondID)
        #expect(background.begunCount == 1, "only the shared drain background token should exist while A inspects and B transcribes")
        #expect(background.activeCount == 1)

        // Expire the drain token while A is inspecting and B is transcribing.
        let drainToken = try #require(background.titles.first?.key)
        background.expire(drainToken)
        #expect(background.activeCount == 0)
        #expect(coordinator.state.hold == .system, "drain expiration while note B is running must persist a system hold")
        #expect(secondRun.stopRequest == .pause(.system), "active transcription B must receive a system stop")

        // Release A's inspection so it returns a valid AudioSummary concurrently, and finish B as paused by system.
        inspectGate.releaseOne()
        secondRun.finish(.paused(.system))
        await coordinator.awaitIdle()
        await coordinator.awaitPostTranscriptionCompressions()

        #expect(audio.compressCallCount == 0, "no export may start for A after drain expired during multi-note drain")
        #expect(background.begunCount == 1, "no replacement compression background token may be acquired after drain expiration")
        #expect(background.activeCount == 0)
        #expect(coordinator.state.hold == .system)
        let firstUpdated = try #require(await notes.note(firstID))
        let secondUpdated = try #require(await notes.note(secondID))
        #expect(firstUpdated.audioFilename == RecordingController.captureFilename)
        #expect(secondUpdated.audioFilename == RecordingController.captureFilename)
        #expect(FileManager.default.fileExists(atPath: firstCAF.path))
        #expect(!FileManager.default.fileExists(atPath: firstM4A.path))
        #expect(FileManager.default.fileExists(atPath: secondCAF.path))
        #expect(!FileManager.default.fileExists(atPath: secondM4A.path))
    }

    /// Regression test (Major 2): when `audio.m4a` already exists at the destination and `audio.inspect(audio.m4a)`
    /// throws an error (e.g. a transient read or decoder failure), compression must NOT treat the error as permission
    /// to delete or overwrite `audio.m4a` — it must bail out with 0 exports, 0 background tokens, and exact bytes preserved.
    @Test func inspectionErrorOnExistingM4APreservesFileWithoutExportOrDeletion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("inspect-m4a-error-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let audio = ScriptedAudio()
        audio.sourceDuration = 10.0
        audio.existingM4ADuration = nil // throws TestError() when inspecting pre-existing audio.m4a
        let background = FakeBackgroundRunner()
        let (notes, _, coordinator) = try makeCoordinator(root: root, audio: audio, background: background)
        _ = try await notes.load()

        var note = Note(title: "Transient Read Failure", audioFilename: RecordingController.captureFilename)
        note.duration = 10.0
        note.status = .ready
        try await notes.create(note)
        let dir = notes.directory(for: note.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let cafURL = dir.appendingPathComponent(RecordingController.captureFilename)
        let m4aURL = dir.appendingPathComponent(RecordingController.compressedFilename)
        let cafBytes = Data("truncated-10s-caf".utf8)
        let existingM4ABytes = Data("complete-30-minute-m4a-transient-error".utf8)
        try cafBytes.write(to: cafURL)
        try existingM4ABytes.write(to: m4aURL)

        try await coordinator.reconcileOnStart()
        await coordinator.awaitPostTranscriptionCompressions()

        #expect(audio.compressCallCount == 0, "inconclusive M4A inspection error must never trigger export")
        #expect(background.begunCount == 0, "inconclusive M4A inspection error must not acquire background time")
        #expect(try Data(contentsOf: m4aURL) == existingM4ABytes, "existing audio.m4a must be preserved untouched")
        #expect(try Data(contentsOf: cafURL) == cafBytes)
        let updated = try #require(await notes.note(note.id))
        #expect(updated.audioFilename == RecordingController.captureFilename)
    }

    /// Regression test (Major 1): when an interrupted export leaves a conclusively empty (0-byte) `audio.m4a`
    /// beside a valid `capture.caf`, recovery must allow replacing the empty destination (even though
    /// `audio.inspect(audio.m4a)` would throw on a 0-byte file) so the valid CAF is not permanently stranded.
    @Test func emptyZeroByteExistingM4AIsReplacedByCompression() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("empty-m4a-replace-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let audio = ScriptedAudio()
        audio.sourceDuration = 12.0
        audio.compressedDuration = 12.0
        audio.existingM4ADuration = nil // throws TestError() if inspect() is called on pre-existing audio.m4a
        let background = FakeBackgroundRunner()
        let (notes, _, coordinator) = try makeCoordinator(root: root, audio: audio, background: background)
        _ = try await notes.load()

        var note = Note(title: "Empty Leftover M4A", audioFilename: RecordingController.captureFilename)
        note.duration = 12.0
        note.status = .ready
        try await notes.create(note)
        let dir = notes.directory(for: note.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let cafURL = dir.appendingPathComponent(RecordingController.captureFilename)
        let m4aURL = dir.appendingPathComponent(RecordingController.compressedFilename)
        try Data("valid-12s-caf".utf8).write(to: cafURL)
        try Data().write(to: m4aURL) // 0-byte empty destination file

        try await coordinator.reconcileOnStart()
        await coordinator.awaitPostTranscriptionCompressions()

        #expect(audio.compressCallCount == 1, "valid CAF beside 0-byte audio.m4a must be compressed")
        #expect(background.begunCount == 1)
        #expect(background.activeCount == 0)
        #expect(try Data(contentsOf: m4aURL) == Data("m4a-bytes".utf8), "0-byte audio.m4a must be replaced with valid export")
        #expect(!FileManager.default.fileExists(atPath: cafURL.path), "capture.caf should be removed after atomic swap")
        let updated = try #require(await notes.note(note.id))
        #expect(updated.audioFilename == RecordingController.compressedFilename)
        #expect(updated.duration == 12.0)
    }

    /// Deterministic event-gated regression test (Major 3): expiring the drain background token between successful
    /// transcription completion (`record()` / `refresh()`) and post-transcription compression scheduling must suppress
    /// scheduling for that drain generation so no compression is scheduled, no export runs, and no replacement
    /// background token is acquired.
    @Test func drainTokenExpirationBetweenTranscriptionCompletionAndCompressionSchedulingSuppressesCompression() async throws {
        final class RecordMirrorGatedPersistence: NotePersisting, @unchecked Sendable {
            private let base: NoteRepository
            private let onMirrorSave: @Sendable () -> Void
            private let allowMirrorSave: DispatchSemaphore
            private let state = Mutex<(armed: Bool, triggered: Bool)>((false, false))

            var root: URL { base.root }

            init(base: NoteRepository, onMirrorSave: @escaping @Sendable () -> Void, allowMirrorSave: DispatchSemaphore) {
                self.base = base
                self.onMirrorSave = onMirrorSave
                self.allowMirrorSave = allowMirrorSave
            }

            func arm() {
                state.withLock { $0.armed = true }
            }

            func load() throws -> LoadReport { try base.load() }

            func save(_ note: Note) throws {
                // Trigger on the `record(.done)` -> `mirror(id, clearingFailure: true)` save after `arm()`.
                let shouldGate = state.withLock { s -> Bool in
                    guard s.armed, !s.triggered else { return false }
                    s.triggered = true
                    return true
                }
                if shouldGate {
                    onMirrorSave()
                    allowMirrorSave.wait()
                }
                try base.save(note)
            }

            func delete(_ id: UUID) throws { try base.delete(id) }
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("drain-expire-record-gap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (enteredRecordStream, enteredRecordCont) = AsyncStream<Void>.makeStream()
        let allowRecordSave = DispatchSemaphore(value: 0)
        let gatedPersistence = RecordMirrorGatedPersistence(
            base: try NoteRepository(root: root),
            onMirrorSave: {
                enteredRecordCont.yield()
                enteredRecordCont.finish()
            },
            allowMirrorSave: allowRecordSave
        )
        let audio = ScriptedAudio()
        let background = FakeBackgroundRunner()
        let (notes, runner, coordinator) = try makeCoordinator(
            root: root,
            audio: audio,
            background: background,
            persistence: gatedPersistence
        )
        _ = try await notes.load()
        try await coordinator.reconcileOnStart()

        let (id, cafURL, m4aURL) = try await createPreservedCAFNote(in: notes, root: root)
        #expect(await coordinator.transcribe(id) == .queued(changed: true))
        while runner.runs.isEmpty || coordinator.state.jobs[id]?.state != .running { await Task.yield() }
        // Arm the persistence gate after claim()'s mirror/refresh has finished, right before transcription finishes,
        // so it deterministically intercepts `record(.done)` -> `mirror()`.
        gatedPersistence.arm()
        runner.runs[0].finish(.done)

        // Wait until `record(.done)` is inside `mirror()` (between transcription completion and compression scheduling).
        for await _ in enteredRecordStream { break }
        #expect(background.begunCount == 1, "only the drain token should have been acquired so far")
        #expect(background.activeCount == 1)

        // Expire the drain token while `record()` is paused before `schedulePostTranscriptionCompression`.
        let drainToken = try #require(background.titles.first?.key)
        background.expire(drainToken)
        #expect(background.activeCount == 0)

        // Resume `record()` -> `refresh()` -> `schedulePostTranscriptionCompression`: must be suppressed!
        allowRecordSave.signal()
        await coordinator.awaitIdle()
        await coordinator.awaitPostTranscriptionCompressions()

        #expect(audio.captureInspectCallCount == 0, "no compression inspection may run after drain expired during record()")
        #expect(audio.compressCallCount == 0, "no export may run after drain expired during record()")
        #expect(background.begunCount == 1, "no replacement background token may be acquired after drain expiration")
        #expect(background.activeCount == 0)
        let updated = try #require(await notes.note(id))
        #expect(updated.audioFilename == RecordingController.captureFilename)
        #expect(FileManager.default.fileExists(atPath: cafURL.path))
        #expect(!FileManager.default.fileExists(atPath: m4aURL.path))
    }
}
