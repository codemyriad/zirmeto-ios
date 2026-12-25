import Foundation
import Testing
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

    private func makeCoordinator(
        root: URL,
        audio: any AudioProcessing,
        isAudioInUse: @escaping @MainActor @Sendable (UUID) -> Bool = { _ in false }
    ) throws -> (
        notes: NoteStore,
        runner: FakeJobRunner,
        coordinator: TranscriptionCoordinator
    ) {
        let notes = NoteStore(persistence: try NoteRepository(root: root))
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
}
