import Foundation
import Testing
import ZirmetoCore
import ZirmetoEngine
import ZirmetoEngineTesting
import ZirmetoNotebook

/// Deterministic tests for post-transcription background M4A compression of `capture.caf`
/// files preserved for Stop-time checkpoint reuse.
@MainActor @Suite(.serialized) struct PostTranscriptionCompressionTests {
    private struct TestError: Error {}

    private final class ScriptedAudio: AudioProcessing, @unchecked Sendable {
        var failCompress = false
        var failInspect = false
        var sourceDuration: TimeInterval = 12.0
        var compressedDuration: TimeInterval = 12.5
        var onCompressStarted: (@Sendable () -> Void)?
        var waitBeforeCompressFinishes: (@Sendable () async -> Void)?

        func inspect(_ url: URL) async throws -> AudioSummary {
            if failInspect { throw TestError() }
            let duration = url.lastPathComponent == RecordingController.captureFilename
                ? sourceDuration
                : compressedDuration
            return AudioSummary(duration: duration, waveform: [0.5])
        }

        func compress(_ source: URL, to destination: URL) async throws {
            onCompressStarted?()
            if let wait = waitBeforeCompressFinishes {
                try? Data("partial".utf8).write(to: destination)
                await wait()
            }
            if failCompress {
                try? Data("partial".utf8).write(to: destination)
                throw TestError()
            }
            try Data("m4a-bytes".utf8).write(to: destination)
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
        persistence: (any NotePersisting)? = nil,
        audioLeases: AudioSourceLeases? = nil,
        background: FakeBackgroundRunner = FakeBackgroundRunner(),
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
        let defaults = UserDefaults(suiteName: "PostTranscriptionCompressionTests.\(UUID().uuidString)")!
        let settings = SettingsStore(defaults: defaults, clock: clock)
        settings.modelsConsentAt = clock.now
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
        let coordinator = TranscriptionCoordinator(parts, settings: settings)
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

    @Test func postTranscriptionCompressionHoldsBackgroundTokenAfterDrainEnds() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("post-compress-bg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (startedStream, startedCont) = AsyncStream<Void>.makeStream()
        let (proceedStream, proceedCont) = AsyncStream<Void>.makeStream()
        let audio = ScriptedAudio()
        audio.onCompressStarted = {
            startedCont.yield()
            startedCont.finish()
        }
        audio.waitBeforeCompressFinishes = {
            for await _ in proceedStream { break }
        }
        let background = FakeBackgroundRunner()
        let (notes, runner, coordinator) = try makeCoordinator(root: root, audio: audio, background: background)
        _ = try await notes.load()
        try await coordinator.reconcileOnStart()

        let (id, cafURL, m4aURL) = try await createPreservedCAFNote(in: notes, root: root)
        #expect(await coordinator.transcribe(id) == .queued(changed: true))
        while runner.runs.isEmpty { await Task.yield() }
        runner.runs[0].finish(.done)
        await coordinator.awaitIdle()

        // Wait until compression is in flight after the drain loop has already ended its own background token.
        for await _ in startedStream { break }
        #expect(background.begunCount == 2, "drain token plus post-transcription compression token")
        #expect(background.endedCount == 1, "drain token ended while compression token stays held")
        #expect(background.activeCount == 1, "compression must retain background execution time")

        proceedCont.yield()
        proceedCont.finish()
        await coordinator.awaitPostTranscriptionCompressions()

        #expect(background.activeCount == 0)
        #expect(background.endedCount == 2)
        let updated = try #require(await notes.note(id))
        #expect(updated.audioFilename == RecordingController.compressedFilename)
        #expect(FileManager.default.fileExists(atPath: m4aURL.path))
        #expect(!FileManager.default.fileExists(atPath: cafURL.path))
    }

    @Test func backgroundExpirationDuringCompressionCancelsWithoutHoldingQueueAndPreservesCAF() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("post-compress-expire-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (startedStream, startedCont) = AsyncStream<Void>.makeStream()
        let (proceedStream, proceedCont) = AsyncStream<Void>.makeStream()
        let audio = ScriptedAudio()
        audio.onCompressStarted = {
            startedCont.yield()
            startedCont.finish()
        }
        audio.waitBeforeCompressFinishes = {
            for await _ in proceedStream { break }
        }
        let background = FakeBackgroundRunner()
        let (notes, runner, coordinator) = try makeCoordinator(root: root, audio: audio, background: background)
        _ = try await notes.load()
        try await coordinator.reconcileOnStart()

        let (id, cafURL, m4aURL) = try await createPreservedCAFNote(in: notes, root: root)
        #expect(await coordinator.transcribe(id) == .queued(changed: true))
        while runner.runs.isEmpty { await Task.yield() }
        runner.runs[0].finish(.done)
        await coordinator.awaitIdle()

        for await _ in startedStream { break }
        #expect(background.activeCount == 1)

        background.expireAll()
        #expect(background.activeCount == 0)
        #expect(coordinator.state.hold == nil, "compression expiry must not place a system hold on the transcription queue")

        proceedCont.yield()
        proceedCont.finish()
        await coordinator.awaitPostTranscriptionCompressions()

        let updated = try #require(await notes.note(id))
        #expect(updated.audioFilename == RecordingController.captureFilename, "expired compression must leave capture.caf intact")
        #expect(FileManager.default.fileExists(atPath: cafURL.path))
        #expect(!FileManager.default.fileExists(atPath: m4aURL.path), "partial audio.m4a must be removed on expiry")
    }

    @Test func alreadyCompressedNoteDoesNotAcquireCompressionBackgroundToken() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("post-compress-m4a-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let audio = ScriptedAudio()
        let background = FakeBackgroundRunner()
        let (notes, runner, coordinator) = try makeCoordinator(root: root, audio: audio, background: background)
        _ = try await notes.load()
        try await coordinator.reconcileOnStart()

        var note = Note(title: "Already M4A", audioFilename: RecordingController.compressedFilename)
        note.duration = 12.0
        note.status = .audioOnly
        try await notes.create(note)

        #expect(await coordinator.transcribe(note.id) == .queued(changed: true))
        while runner.runs.isEmpty { await Task.yield() }
        runner.runs[0].finish(.done)
        await coordinator.awaitIdle()
        await coordinator.awaitPostTranscriptionCompressions()

        #expect(background.begunCount == 1, "only the drain token should be acquired for an audio.m4a note")
        #expect(background.endedCount == 1)
        #expect(background.activeCount == 0)
    }

    @Test func launchRecoveryCleansOrphanedM4AAndCompressesStrandedCompletedCAFWithBackgroundToken() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("post-compress-launch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let (startedStream, startedCont) = AsyncStream<Void>.makeStream()
        let (proceedStream, proceedCont) = AsyncStream<Void>.makeStream()
        let audio = ScriptedAudio()
        audio.onCompressStarted = {
            startedCont.yield()
            startedCont.finish()
        }
        audio.waitBeforeCompressFinishes = {
            for await _ in proceedStream { break }
        }
        let background = FakeBackgroundRunner()
        let (notes, _, coordinator) = try makeCoordinator(root: root, audio: audio, background: background)

        // Completed note stranded on capture.caf with an orphaned/truncated audio.m4a beside it.
        var note = Note(title: "Stranded CAF", audioFilename: RecordingController.captureFilename)
        note.duration = 12.0
        note.status = .ready
        note.transcript = [TranscriptSegment(text: "Done.", start: 0, end: 1)]
        try await notes.create(note)
        let dir = notes.directory(for: note.id)
        let cafURL = dir.appendingPathComponent(RecordingController.captureFilename)
        let m4aURL = dir.appendingPathComponent(RecordingController.compressedFilename)
        try Data("caf-pcm".utf8).write(to: cafURL)
        try Data("orphaned-partial-m4a".utf8).write(to: m4aURL)

        _ = try await notes.load()
        try await coordinator.reconcileOnStart()

        for await _ in startedStream { break }
        #expect(background.begunCount == 1, "launch-recovered compression must hold its own background token")
        #expect(background.activeCount == 1)

        proceedCont.yield()
        proceedCont.finish()
        await coordinator.awaitPostTranscriptionCompressions()

        #expect(background.activeCount == 0)
        #expect(background.endedCount == 1)
        let updated = try #require(await notes.note(note.id))
        #expect(updated.audioFilename == RecordingController.compressedFilename)
        #expect(updated.duration == 12.5)
        #expect(try Data(contentsOf: m4aURL) == Data("m4a-bytes".utf8))
        #expect(!FileManager.default.fileExists(atPath: cafURL.path))
    }

    @Test func launchRecoverySkipsActiveRecordingPausedJobAudioOnlyAndTrashedCAFNotes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("post-compress-launch-skip-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let audio = ScriptedAudio()
        let background = FakeBackgroundRunner()
        let (notes, _, coordinator) = try makeCoordinator(root: root, audio: audio, background: background)

        func makeCAFNote(title: String, status: NoteStatus, trashedAt: Date? = nil, withOrphanM4A: Bool = false) async throws -> (UUID, URL, URL) {
            var note = Note(title: title, audioFilename: RecordingController.captureFilename)
            note.duration = 12.0
            note.status = status
            note.trashedAt = trashedAt
            try await notes.create(note)
            let dir = notes.directory(for: note.id)
            let cafURL = dir.appendingPathComponent(RecordingController.captureFilename)
            let m4aURL = dir.appendingPathComponent(RecordingController.compressedFilename)
            try Data("caf-pcm".utf8).write(to: cafURL)
            if withOrphanM4A { try Data("orphan".utf8).write(to: m4aURL) }
            return (note.id, cafURL, m4aURL)
        }

        let (activeID, activeCAF, activeM4A) = try await makeCAFNote(title: "Active", status: .ready, withOrphanM4A: true)
        let (pausedID, pausedCAF, _) = try await makeCAFNote(title: "Paused Job", status: .ready)
        let (audioOnlyID, audioOnlyCAF, _) = try await makeCAFNote(title: "Audio Only", status: .audioOnly)
        let (trashedID, trashedCAF, _) = try await makeCAFNote(title: "Trashed", status: .ready, trashedAt: Date(timeIntervalSince1970: 1_700_000_000))

        try JobRepository(root: root).save([
            Job(noteID: pausedID, seq: 1, kind: .transcribe, state: .paused, pauseReason: .user, enqueuedAt: Date(timeIntervalSince1970: 1_700_000_000)),
        ])

        _ = try await notes.load()
        try await coordinator.reconcileOnStart(activeNoteID: activeID)
        await coordinator.awaitPostTranscriptionCompressions()

        #expect(background.begunCount == 0, "none of the skipped notes should schedule compression")
        for (id, cafURL) in [(activeID, activeCAF), (pausedID, pausedCAF), (audioOnlyID, audioOnlyCAF), (trashedID, trashedCAF)] {
            #expect(await notes.note(id)?.audioFilename == RecordingController.captureFilename)
            #expect(FileManager.default.fileExists(atPath: cafURL.path))
        }
        #expect(FileManager.default.fileExists(atPath: activeM4A.path), "active recording directory must be left untouched")
    }

    @Test func launchRecoverySkipsStrandedCAFWhenQueueFileIsUnreadable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("post-compress-launch-unreadable-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let audio = ScriptedAudio()
        let background = FakeBackgroundRunner()
        let (notes, _, coordinator) = try makeCoordinator(root: root, audio: audio, background: background)

        var note = Note(title: "Stranded CAF", audioFilename: RecordingController.captureFilename)
        note.duration = 12.0
        note.status = .ready
        try await notes.create(note)
        let cafURL = notes.directory(for: note.id).appendingPathComponent(RecordingController.captureFilename)
        try Data("caf-pcm".utf8).write(to: cafURL)

        try Data(#"{"version":2,"jobs":[]}"#.utf8).write(to: root.appendingPathComponent(JobRepository.filename))

        _ = try await notes.load()
        await #expect(throws: JobStore.Failure.newerVersion(2)) { try await coordinator.reconcileOnStart() }
        await coordinator.awaitPostTranscriptionCompressions()

        #expect(background.begunCount == 0)
        #expect(await notes.note(note.id)?.audioFilename == RecordingController.captureFilename)
        #expect(FileManager.default.fileExists(atPath: cafURL.path))
    }
}
