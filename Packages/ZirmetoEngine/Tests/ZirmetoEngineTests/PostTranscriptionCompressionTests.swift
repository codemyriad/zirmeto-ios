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
        var compressedDuration: TimeInterval = 12.5
        var onCompressStarted: (@Sendable () -> Void)?

        func inspect(_ url: URL) async throws -> AudioSummary {
            if failInspect { throw TestError() }
            return AudioSummary(duration: compressedDuration, waveform: [0.5])
        }

        func compress(_ source: URL, to destination: URL) async throws {
            onCompressStarted?()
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
            background: FakeBackgroundRunner(),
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

    /// Event-gated regression test: playback starts preparing while compression holds the exclusive writer
    /// reservation during publication. Playback must wait until publication and off-main `capture.caf` deletion
    /// complete, then resolve and open `audio.m4a` while retaining its reader lease until playback leaves.
    @Test func playbackStartedDuringPublicationWaitsAndOpensCompressedM4A() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("post-compress-playback-race-\(UUID().uuidString)")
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

        for await _ in enteredPublishStream { break }
        #expect(audioLeases.isLeased(id))

        // Playback acquires its reader lease before resolving the audio URL, then retains it while active.
        let playbackTask = Task<(lease: AudioSourceLeases.Token, filename: String, bytes: Data), Error> {
            let lease = await audioLeases.acquireReader(id)
            let note = try #require(await notes.note(id))
            let url = notes.audioURL(for: note)
            let bytes = try Data(contentsOf: url)
            return (lease, note.audioFilename, bytes)
        }
        while audioLeases.waitingReaderCount(for: id) == 0 { await Task.yield() }

        allowSwapSave.signal()
        await coordinator.awaitIdle()
        await coordinator.awaitPostTranscriptionCompressions()

        let opened = try await playbackTask.value
        #expect(opened.filename == RecordingController.compressedFilename)
        #expect(opened.bytes == Data("m4a-bytes".utf8))
        #expect(FileManager.default.fileExists(atPath: m4aURL.path))
        #expect(!FileManager.default.fileExists(atPath: cafURL.path))
        #expect(audioLeases.isLeased(id), "playback retains its reader lease while owning the player")
        opened.lease.release()
        #expect(!audioLeases.isLeased(id), "lease is released once playback leaves")
    }

    /// Regression test: portable and archive exports resolve authoritative audio filenames directly from `NoteStore`
    /// under the lease so a delayed `LibraryStore` mirror referencing `capture.caf` never breaks export, while
    /// preserving local transcript edits held on `LibraryStore`'s note snapshot.
    @Test func exportsResolveAuthoritativeM4AWhenLibraryMirrorIsStaleAndPreserveLocalEdits() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("post-compress-stale-mirror-\(UUID().uuidString)")
        let exportFolder = root.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exportFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let library = LibraryStore(root: root) { _ in }
        await library.load()
        let noteStore = try #require(library.noteStore)
        let audioLeases = AudioSourceLeases()

        var note = Note(title: "Mirror Test", audioFilename: RecordingController.captureFilename)
        note.duration = 12.0
        note.status = .ready
        note.transcript = [TranscriptSegment(text: "Original words", start: 0, end: 1)]
        try await noteStore.create(note)
        let dir = noteStore.directory(for: note.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let cafURL = dir.appendingPathComponent(RecordingController.captureFilename)
        let m4aURL = dir.appendingPathComponent(RecordingController.compressedFilename)
        try Data("caf-pcm".utf8).write(to: cafURL)

        // Reload library so its mirror sees `capture.caf`.
        await library.load()
        #expect(library.note(note.id)?.audioFilename == RecordingController.captureFilename)

        // Simulate compression publishing `audio.m4a` and deleting `capture.caf` in `NoteStore`,
        // while a local transcript edit sits on `LibraryStore`'s mirror (before mirror catches up).
        try await noteStore.mutate(note.id) { stored in
            stored.audioFilename = RecordingController.compressedFilename
            stored.duration = 12.5
        }
        try Data("m4a-bytes".utf8).write(to: m4aURL)
        try FileManager.default.removeItem(at: cafURL)

        var localSnapshot = try #require(library.note(note.id))
        localSnapshot.transcript = [TranscriptSegment(text: "Edited local words", start: 0, end: 1)]
        localSnapshot.saveCurrentVersion(.editedTranscript)

        let portable = PortableExportService(
            audio: FakeAudioProcessing(duration: 12.5, opensAnyFile: true),
            provenance: ProvenanceFiles(notes: noteStore),
            unassignedLabel: "Unknown speaker"
        )

        // 1. Portable export path: resolves authoritative `audio.m4a` from `NoteStore` under lease, preserves edits.
        let portableURL = try await audioLeases.withLease(note.id) {
            let (original, playable) = try #require(await library.authoritativeAudioURLs(for: note.id))
            #expect(original.lastPathComponent == RecordingController.compressedFilename)
            #expect(playable.lastPathComponent == RecordingController.compressedFilename)
            return try await portable.export(
                ExportSheetState.portableSnapshot(localSnapshot),
                original: original,
                playable: playable,
                into: exportFolder,
                filename: "portable"
            )
        }
        let doc = ZirmetoDocument.read(portableURL)
        let defaultID = try #require(doc.defaultId)
        let body = try #require(doc.variants.first { $0.id == defaultID }?.body)
        #expect(try Transcript.fromJSON(body).words.map(\.text).joined(separator: " ").contains("Edited"))

        // 2. Archive snapshot path: also resolves authoritative `audio.m4a` under lease and succeeds.
        let archiveFolder = exportFolder.appendingPathComponent("archive", isDirectory: true)
        try FileManager.default.createDirectory(at: archiveFolder, withIntermediateDirectories: true)
        let archiveURL = try await audioLeases.withLease(note.id) {
            let (original, playable) = try #require(await library.authoritativeAudioURLs(for: note.id))
            return try await portable.archiveSnapshot(
                localSnapshot,
                original: original,
                playable: playable,
                into: archiveFolder
            )
        }
        #expect(FileManager.default.fileExists(atPath: archiveURL.path))
    }
}
