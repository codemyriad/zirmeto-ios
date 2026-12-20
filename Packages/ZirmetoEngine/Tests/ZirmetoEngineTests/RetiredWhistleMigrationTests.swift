import Foundation
import Testing
@testable import ZirmetoEngine
import ZirmetoEngineTesting
import ZirmetoNotebook

/// D-1662 / D-1665: Queued, paused, and checkpointed jobs stored with retired `recognizer == "whistle"` must
/// re-route cleanly to the active selected recognizer, discarding incompatible Whistle checkpoints while preserving audio.
@MainActor @Suite(.serialized) struct RetiredWhistleMigrationTests {
    @Test func pausedAndCheckpointedWhistleJobMigratesToSelectedRecognizerOnRetry() async throws {
        let h = try QueueHarness(recognizer: SpeechRecognizer.cohereNano.rawValue)
        defer { h.tearDown() }
        try await h.start()
        let id = try await h.note("Legacy Whistle")
        try await h.jobs.enqueue(id, kind: .transcribe, language: "en-US", now: h.clock.now,
                                 recognizer: SpeechRecognizer.whistle.rawValue)
        try await h.jobs.transition(id, now: h.clock.now) { $0.state = .paused }
        h.checkpoints.save(id, .saved(doneMs: 12_000, totalMs: 60_000, words: 20))
        #expect(await h.checkpoints.status(of: id) != .missing)

        let outcome = await h.coordinator.transcribe(id, kind: .transcribe)
        #expect(outcome == .queued(changed: true))
        #expect(await h.checkpoints.status(of: id) == .missing, "Incompatible Whistle checkpoint must be discarded")

        let run = try await h.run(0)
        #expect(run.job.recognizer == SpeechRecognizer.cohereNano.rawValue)
        run.finish(.done)
        await h.coordinator.awaitIdle()
    }

    @Test func alreadyQueuedWhistleJobReroutesOnClaimAndDiscardsCheckpoint() async throws {
        let h = try QueueHarness(recognizer: SpeechRecognizer.cohereNano.rawValue)
        defer { h.tearDown() }
        let id = try await h.note("Queued Whistle")
        try await h.jobs.enqueue(id, kind: .transcribe, language: "en-US", now: h.clock.now,
                                 recognizer: SpeechRecognizer.whistle.rawValue)
        h.checkpoints.save(id, .saved(doneMs: 8_000, totalMs: 30_000, words: 10))
        #expect(await h.checkpoints.status(of: id) != .missing)

        try await h.start()
        let run = try await h.run(0)
        #expect(await h.checkpoints.status(of: id) == .missing, "Incompatible Whistle checkpoint must be discarded on claim")
        #expect(run.job.recognizer == SpeechRecognizer.cohereNano.rawValue)
        run.finish(.done)
        await h.coordinator.awaitIdle()
    }

    @Test func pausedWhistleJobWithFallbackFailureAndDraftNamesMigratesWithoutLosingNames() async throws {
        let h = try QueueHarness(recognizer: SpeechRecognizer.cohereNano.rawValue)
        defer { h.tearDown() }
        try await h.start()
        let id = try await h.note("Fallback Whistle With Names")
        try await h.notes.update(id) { $0.fallbackFailure = .memory }
        try await h.jobs.enqueue(id, kind: .transcribe, language: "en-US", now: h.clock.now,
                                 recognizer: SpeechRecognizer.whistle.rawValue)
        try await h.jobs.transition(id, now: h.clock.now) { $0.state = .paused }
        h.checkpoints.save(id, .saved(doneMs: 12_000, totalMs: 60_000, words: 20))
        h.checkpoints.addNames(id)

        let outcome = await h.coordinator.transcribe(id, kind: .transcribe)
        #expect(outcome == .queued(changed: true))
        #expect(await h.checkpoints.status(of: id) == .missing, "Incompatible Whistle checkpoint cursor must be cleared")
        #expect(await h.checkpoints.holdsDraft(id), "Draft speaker names must be preserved during Whistle migration")

        let run = try await h.run(0)
        #expect(run.job.recognizer == SpeechRecognizer.cohereNano.rawValue)
        run.finish(.done)
        await h.coordinator.awaitIdle()
    }
}
