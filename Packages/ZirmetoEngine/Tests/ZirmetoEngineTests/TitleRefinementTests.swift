import Foundation
import Synchronization
import Testing
import ZirmetoNotebook
@testable import ZirmetoEngine

/// Which model may refine a title (D-1488, the write vectors of D-1531).
@Suite struct TitleRefinementPolicyTests {
    private func model(_ id: String = "tiny", path: TitleRefinementModel.Path = .titleOnly, bytes: Int64? = 229_000_000,
                       consented: Bool = true, installed: Bool = true, pinned: Bool = true, fits: Bool = true) -> TitleRefinementModel {
        TitleRefinementModel(id: id, path: path, additionalBytes: bytes, consented: consented, installed: installed,
                             pinned: pinned, fits: fits, contextSize: 4096) { throw CancellationError() }
    }

    @Test func onlyAChosenInstalledPinnedModelThatFitsMayRun() {
        #expect(TitleRefinementPolicy.isEligible(model()))
        #expect(!TitleRefinementPolicy.isEligible(model(consented: false)))
        #expect(!TitleRefinementPolicy.isEligible(model(installed: false)))
        #expect(!TitleRefinementPolicy.isEligible(model(pinned: false)))
        #expect(!TitleRefinementPolicy.isEligible(model(fits: false)))
    }

    @Test func aTitleOnlyModelStaysUnderTheCeilingAndItsSizeIsKnown() {
        #expect(TitleRefinementPolicy.isEligible(model(bytes: 600_000_000)))
        #expect(!TitleRefinementPolicy.isEligible(model(bytes: 600_000_001)))
        #expect(!TitleRefinementPolicy.isEligible(model(bytes: nil)))
        #expect(!TitleRefinementPolicy.isEligible(model(bytes: 0)))
    }

    @Test func theSummaryModelIsReusedOnlyWhenNothingMoreIsDownloaded() {
        #expect(TitleRefinementPolicy.isEligible(model(path: .existingTier, bytes: 0)))
        #expect(!TitleRefinementPolicy.isEligible(model(path: .existingTier, bytes: 1)))
    }

    @Test func theSmallestFootprintComesFirst() {
        let tier = model("tier", path: .existingTier, bytes: 0), stretch = model("stretch", bytes: 533_000_000)
        #expect(TitleRefinementPolicy.choose([tier, stretch, model()])?.id == "tiny")
        #expect(TitleRefinementPolicy.choose([tier, stretch, model(installed: false)])?.id == "stretch")
        #expect(TitleRefinementPolicy.choose([tier])?.id == "tier")
        #expect(TitleRefinementPolicy.choose([]) == nil)
    }

    @Test func unknownOrInsufficientAvailableMemoryNeverFitsTitleOnlyModel() {
        #expect(!TitleRefinementPolicy.fitsTitleOnlyModel(availableMemoryBytes: nil))
        #expect(!TitleRefinementPolicy.fitsTitleOnlyModel(availableMemoryBytes: 0))
        #expect(!TitleRefinementPolicy.fitsTitleOnlyModel(availableMemoryBytes: TitleRefinementPolicy.titleOnlyMinimumAvailableMemoryBytes - 1))
        #expect(TitleRefinementPolicy.fitsTitleOnlyModel(availableMemoryBytes: TitleRefinementPolicy.titleOnlyMinimumAvailableMemoryBytes))
    }
}

@Suite struct TitleRefinementServiceTests {
    /// Answers with `reply`; while `held`, each call waits until it is cancelled or released.
    private final class Backend: LocalLLMBackend {
        let modelName = "tiny"
        let replyForRequest: @Sendable (LocalLLMCompletionRequest) -> String
        let finishReason: String
        let calls = Mutex(0)
        let loads = Mutex(0)
        let prompts = Mutex<[String]>([])
        let requests = Mutex<[LocalLLMCompletionRequest]>([])
        let onCall: @Sendable () async throws -> Void
        init(_ reply: String = "Harbor Rollout Plan", finishReason: String = "stop",
             onCall: @escaping @Sendable () async throws -> Void = {}) {
            self.replyForRequest = { _ in reply }; self.finishReason = finishReason; self.onCall = onCall
        }
        init(replyForRequest: @escaping @Sendable (LocalLLMCompletionRequest) -> String, finishReason: String = "stop",
             onCall: @escaping @Sendable () async throws -> Void = {}) {
            self.replyForRequest = replyForRequest; self.finishReason = finishReason; self.onCall = onCall
        }
        func complete(_ request: LocalLLMCompletionRequest) async throws -> LocalLLMCompletionResponse {
            calls.withLock { $0 += 1 }
            prompts.withLock { $0.append(request.messages[1].content) }
            requests.withLock { $0.append(request) }
            try await onCall()
            return LocalLLMCompletionResponse(content: replyForRequest(request), finishReason: finishReason)
        }
    }

    private struct Harness {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let notes: NoteStore
        let suspended = SuspendedFlag()
        let budget = NativeBudget()
        init() throws { notes = try NoteStore(root: root) }

        func service(_ backend: Backend, installed: Bool = true, fits: Bool = true) -> TitleRefinementService {
            let model = TitleRefinementModel(id: "tiny", path: .titleOnly, additionalBytes: 229_000_000, consented: true,
                                             installed: installed, pinned: true, fits: fits, contextSize: 8192) {
                backend.loads.withLock { $0 += 1 }
                return backend
            }
            return TitleRefinementService(notes: notes, models: { [model] }, isSuspended: { [suspended] in suspended.value }, budget: budget)
        }

        func add(_ title: String = "Voice note", source: NoteTitleSource = .meetingWindow, draft: String? = "Harbor rollout",
                 change: (inout Note) -> Void = { _ in }) async throws -> UUID {
            var note = Note(title: title)
            note.titleSource = source
            note.applyDraftTitle(draft)
            note.status = .ready; note.language = "en-US"
            note.speakers = [NoteSpeaker(id: "a", name: "Elena"), NoteSpeaker(id: "tv", name: "Radio", background: true)]
            note.transcript = [
                TranscriptSegment(text: "We should review the Harbor rollout plan.", start: 0, end: 4, speakerID: "a"),
                TranscriptSegment(text: "Traffic on the ring road.", start: 4, end: 6, speakerID: "tv"),
                TranscriptSegment(text: "The Harbor rollout starts next week.", start: 6, end: 9, speakerID: "a")
            ]
            change(&note)
            try await notes.save(note)
            return note.id
        }

        func title(_ id: UUID) async -> String? { await notes.note(id)?.title }
    }

    private final class SuspendedFlag: Sendable {
        private let flag = Mutex(false)
        var value: Bool { flag.withLock { $0 } }
        func set(_ value: Bool) { flag.withLock { $0 = value } }
    }

    @Test func aDraftIsRefinedOnceAndReadsOnlyTheMeeting() async throws {
        let h = try Harness(), backend = Backend(), service = h.service(backend)
        defer { try? FileManager.default.removeItem(at: h.root) }
        let id = try await h.add()
        await service.conditionsChanged(); await service.settle()
        let note = try #require(await h.notes.note(id))
        #expect(note.title == "Harbor Rollout Plan" && note.titleSource == .meetingWindow && note.titleGeneration == .refined)
        let request = try #require(backend.requests.withLock { $0.first })
        #expect(request.messages[0].content == LocalLLMTitleEngine.standaloneTitleSystemPrompt)
        #expect(request.thinkingBudget == 0)
        #expect(request.chatTemplateKwargs == ["enable_thinking": false])
        #expect(request.responseFormat == nil)
        let prompt = request.messages[1].content
        #expect(prompt.contains("draft: Harbor rollout"))
        #expect(prompt.contains("language: en-US"))
        #expect(prompt.contains("We should review the Harbor rollout plan.\nThe Harbor rollout starts next week."))
        #expect(!prompt.contains("Elena:") && !prompt.contains("Radio") && !prompt.contains("ring road"),
                "speaker prefixes and background voices are excluded from standalone evidence")
        await service.conditionsChanged(); await service.settle()
        #expect(backend.calls.withLock { $0 } == 1)
        #expect(!h.budget.isHeld)
    }

    @Test func titlesThatAreNotZirmetosAreNeverSentToTheModel() async throws {
        let h = try Harness(), backend = Backend(), service = h.service(backend)
        defer { try? FileManager.default.removeItem(at: h.root) }
        let mine = try await h.add("Mine", source: .user)
        _ = try await h.add { $0.trashedAt = Date() }
        _ = try await h.add { $0.transcript = [] }
        _ = try await h.add { $0.applyRefinedTitle("Refined already") }
        await service.conditionsChanged(); await service.settle()
        #expect(backend.calls.withLock { $0 } == 0 && backend.loads.withLock { $0 } == 0, "no model is even loaded")
        #expect(await h.title(mine) == "Mine")
    }

    @Test func withoutAnInstalledModelTheDraftStays() async throws {
        let h = try Harness(), backend = Backend(), service = h.service(backend, installed: false)
        defer { try? FileManager.default.removeItem(at: h.root) }
        let id = try await h.add()
        await service.conditionsChanged(); await service.settle()
        #expect(await h.title(id) == "Harbor rollout")
        #expect(backend.loads.withLock { $0 } == 0)
    }

    /// A note transcribed before Zirmeto was closed gets its title once the launch has checked the model.
    @Test func aDraftFromBeforeTheModelWasCheckedIsRefinedOnceItIs() async throws {
        let h = try Harness(), backend = Backend(), checked = SuspendedFlag()
        defer { try? FileManager.default.removeItem(at: h.root) }
        let id = try await h.add()
        let model = TitleRefinementModel(id: "tiny", path: .titleOnly, additionalBytes: 229_000_000, consented: true,
                                         installed: true, pinned: true, fits: true, contextSize: 8192) { backend }
        let service = TitleRefinementService(notes: h.notes, models: { checked.value ? [model] : [] },
                                             isSuspended: { false }, budget: h.budget)
        await service.conditionsChanged(); await service.settle()
        #expect(await h.title(id) == "Harbor rollout")
        checked.set(true)
        await service.conditionsChanged(); await service.settle()
        #expect(await h.title(id) == "Harbor Rollout Plan")
    }

    @Test func aRenameWhileTheModelWritesWins() async throws {
        let h = try Harness()
        defer { try? FileManager.default.removeItem(at: h.root) }
        let id = try await h.add()
        let service = h.service(Backend(onCall: { [notes = h.notes] in _ = try await notes.mutate(id) { $0.rename(to: "Mine") } }))
        await service.conditionsChanged(); await service.settle()
        #expect(await h.title(id) == "Mine")
    }

    @Test func aTitleForWordsThatChangedMeanwhileIsDropped() async throws {
        let h = try Harness()
        defer { try? FileManager.default.removeItem(at: h.root) }
        let id = try await h.add()
        let edits = Mutex(0)
        let backend = Backend(onCall: { [notes = h.notes] in
            guard edits.withLock({ $0 += 1; return $0 }) == 1 else { throw CancellationError() }
            _ = try await notes.mutate(id) {
                $0.transcript = [
                    TranscriptSegment(text: "Other Harbor rollout details here.", start: 0, end: 1),
                    TranscriptSegment(text: "Another Harbor rollout note.", start: 1, end: 2)
                ]
            }
        })
        let service = h.service(backend)
        await service.conditionsChanged(); await service.settle()
        #expect(await h.title(id) == "Harbor rollout")
        #expect(edits.withLock { $0 } == 2, "the new words are tried on their own")
    }

    @Test func anAnswerWithoutAUsableTitleIsNotAskedForAgain() async throws {
        let h = try Harness(), backend = Backend("Thinking Process: Weekly Sync"), service = h.service(backend)
        defer { try? FileManager.default.removeItem(at: h.root) }
        let id = try await h.add()
        for _ in 0..<3 { await service.conditionsChanged(); await service.settle() }
        #expect(await h.title(id) == "Harbor rollout")
        #expect(backend.calls.withLock { $0 } == 1)
    }

    /// Transcription waits until the model is released, and the interrupted title is made after it.
    @Test(.timeLimit(.minutes(1))) func transcriptionStopsTheModelAndTheTitleIsMadeAfterwards() async throws {
        let h = try Harness()
        defer { try? FileManager.default.removeItem(at: h.root) }
        let id = try await h.add()
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        let first = Mutex(true)
        let service = h.service(Backend(onCall: {
            guard first.withLock({ let was = $0; $0 = false; return was }) else { return }
            start.yield()
            while true { try await Task.sleep(for: .seconds(3600)) } // Ends only by its cancellation.
        }))
        await service.conditionsChanged()
        for await _ in started { break }
        #expect(h.budget.isHeld)
        await service.beginPreemption()
        #expect(!h.budget.isHeld, "the native memory is free before the audio work starts")
        await service.conditionsChanged(); await service.settle()
        #expect(await h.title(id) == "Harbor rollout", "nothing runs during the audio work")
        await service.endPreemption(); await service.settle()
        #expect(await h.title(id) == "Harbor Rollout Plan")
    }

    @Test func nothingRunsWhileTheDeviceCannotSpareIt() async throws {
        let h = try Harness(), service = h.service(Backend())
        defer { try? FileManager.default.removeItem(at: h.root) }
        let id = try await h.add()
        h.suspended.set(true)
        await service.conditionsChanged(); await service.settle()
        #expect(await h.title(id) == "Harbor rollout")
        h.suspended.set(false)
        await service.conditionsChanged(); await service.settle()
        #expect(await h.title(id) == "Harbor Rollout Plan")
    }

    @Test func unknownOrUnavailableFitNeverLoadsTheModel() async throws {
        let h = try Harness(), backend = Backend(), service = h.service(backend, fits: false)
        defer { try? FileManager.default.removeItem(at: h.root) }
        let id = try await h.add()
        await service.conditionsChanged(); await service.settle()
        #expect(await h.title(id) == "Harbor rollout")
        #expect(backend.loads.withLock { $0 } == 0)
        #expect(backend.calls.withLock { $0 } == 0)
    }

    @Test func dateOrRoomOnlyOrMissingDraftAndUnsupportedLanguageNeverLoadTheModel() async throws {
        let h = try Harness(), backend = Backend(), service = h.service(backend)
        defer { try? FileManager.default.removeItem(at: h.root) }
        let datedDefault = try await h.add("Voice note 8 Oct, 09:41", draft: nil)
        let roomDate = try await h.add("Voice note", draft: "Room A · 2026-10-08") {
            $0.transcript = [TranscriptSegment(text: "Quick check in on Monday.", start: 0, end: 2)]
        }
        let unsupportedLang = try await h.add { $0.language = "fr-FR" }
        let undNoFiller = try await h.add {
            $0.language = "und"
            $0.transcript = [
                TranscriptSegment(text: "Harbor rollout alpha beta gamma delta.", start: 0, end: 2),
                TranscriptSegment(text: "Harbor rollout epsilon zeta eta theta.", start: 2, end: 4)
            ]
        }
        await service.conditionsChanged(); await service.settle()
        #expect(backend.loads.withLock { $0 } == 0)
        #expect(backend.calls.withLock { $0 } == 0)
        #expect(await h.title(datedDefault) == "Voice note 8 Oct, 09:41")
        #expect(await h.title(roomDate) == "Room A · 2026-10-08")
        #expect(await h.title(unsupportedLang) == "Harbor rollout")
        #expect(await h.title(undNoFiller) == "Harbor rollout")
    }

    @Test func undeterminedLanguageWithKnownFillerPassesUndToStandalonePrompt() async throws {
        let h = try Harness(), backend = Backend("Harbor Rollout Plan"), service = h.service(backend)
        defer { try? FileManager.default.removeItem(at: h.root) }
        let id = try await h.add {
            $0.language = "und"
            $0.transcript = [
                TranscriptSegment(text: "We should do the Harbor rollout plan right now.", start: 0, end: 3, speakerID: "a"),
                TranscriptSegment(text: "I think that the Harbor rollout is good for us.", start: 3, end: 6, speakerID: "a")
            ]
        }
        await service.conditionsChanged(); await service.settle()
        #expect(await h.title(id) == "Harbor Rollout Plan")
        let prompt = try #require(backend.prompts.withLock { $0.first })
        #expect(prompt.contains("language: und"))
    }

    @Test func decomposedAccentedInputNormalizesAndRefines() async throws {
        let h = try Harness(), backend = Backend("Piano qualita\u{300} acqua"), service = h.service(backend)
        defer { try? FileManager.default.removeItem(at: h.root) }
        let id = try await h.add(draft: "qualità acqua") {
            $0.language = "it-IT"
            $0.transcript = [
                TranscriptSegment(text: "Piano per la qualita\u{300} acqua.", start: 0, end: 2, speakerID: "a"),
                TranscriptSegment(text: "Rivediamo qualità acqua domani.", start: 2, end: 4, speakerID: "a")
            ]
        }
        await service.conditionsChanged(); await service.settle()
        #expect(await h.title(id) == "Piano qualità acqua")
        let prompt = try #require(backend.prompts.withLock { $0.first })
        #expect(prompt.contains("draft: qualità acqua"))
        #expect(prompt.contains("Piano per la qualità acqua.\nRivediamo qualità acqua domani."))
    }

    @Test func concurrentAppleResultClearedTitleAndSpeakerChangeDropStaleGeneration() async throws {
        let h = try Harness()
        defer { try? FileManager.default.removeItem(at: h.root) }

        // 1. Concurrent Apple FoundationModels result wins.
        let appleID = try await h.add()
        let appleService = h.service(Backend(onCall: { [notes = h.notes] in
            _ = try await notes.mutate(appleID) { $0.applyRefinedTitle("Apple Harbor Suppliers") }
        }))
        await appleService.conditionsChanged(); await appleService.settle()
        #expect(await h.title(appleID) == "Apple Harbor Suppliers")

        // 2. Cleared/reset title wins.
        let clearedID = try await h.add()
        let clearedService = h.service(Backend(onCall: { [notes = h.notes] in
            _ = try await notes.mutate(clearedID) {
                $0.title = "Voice note 8 Oct, 09:41"
                $0.titleGeneration = nil
            }
        }))
        await clearedService.conditionsChanged(); await clearedService.settle()
        #expect(await h.title(clearedID) == "Voice note 8 Oct, 09:41")

        // 3. Speaker marked background meanwhile drops the stale generation.
        let speakerID = try await h.add()
        let speakerService = h.service(Backend(onCall: { [notes = h.notes] in
            _ = try await notes.mutate(speakerID) {
                $0.speakers = [NoteSpeaker(id: "a", name: "Elena", background: true)]
            }
        }))
        await speakerService.conditionsChanged(); await speakerService.settle()
        #expect(await h.title(speakerID) == "Harbor rollout")
    }

    @Test func matchingVerifiedSummaryUsesHybridPathAndStaleSummaryFallsBackToStandalone() async throws {
        let h = try Harness()
        defer { try? FileManager.default.removeItem(at: h.root) }

        let validMarkdown = "# Meeting Summary\n\n## Overview\nHarbor rollout cutover.\n\n## Key Points\n- Cutover.\n\n## Decisions\nNone.\n\n## Action Items\nNone.\n\n## Open Questions\nNone.\n\n## Next Step\nNone."
        #expect(LocalLLMSummaryVerifier.verify(validMarkdown).ok)

        let matchingID = try await h.add { note in
            let digest = NoteSummary.transcriptDigest(for: note)
            let summary = NoteSummary(
                markdown: validMarkdown,
                modelId: "gemma-4-e2b@sha",
                generatedAtUtc: "2026-10-08T09:41:00Z",
                transcriptDigest: digest
            )
            note.applySummary(summary, expectedDigest: digest)
        }
        let hybridBackend = Backend(#"{"candidates":["Harbor Rollout Plan","Harbor Cutover Plan","Harbor Rollout Schedule"],"best_title":"Harbor Cutover Plan"}"#)
        let hybridService = h.service(hybridBackend)
        await hybridService.conditionsChanged(); await hybridService.settle()
        #expect(await h.title(matchingID) == "Harbor Cutover Plan")
        let hybridReq = try #require(hybridBackend.requests.withLock { $0.first })
        #expect(hybridReq.responseFormat == LocalLLMTitleEngine.refinedTitleSchema)
        #expect(hybridReq.messages[1].content.contains("Harbor rollout cutover."))

        let staleID = try await h.add { note in
            note.summary = NoteSummary(
                markdown: "# Meeting Summary\n\n## Overview\nStale unrelated summary.",
                modelId: "gemma-4-e2b@sha",
                generatedAtUtc: "2026-10-08T09:41:00Z",
                transcriptDigest: String(repeating: "0", count: 64)
            )
        }
        let standaloneBackend = Backend("Harbor Rollout Plan")
        let standaloneService = h.service(standaloneBackend)
        await standaloneService.conditionsChanged(); await standaloneService.settle()
        #expect(await h.title(staleID) == "Harbor Rollout Plan")
        let standaloneReq = try #require(standaloneBackend.requests.withLock { $0.first })
        #expect(standaloneReq.responseFormat == nil)
        #expect(standaloneReq.messages[0].content == LocalLLMTitleEngine.standaloneTitleSystemPrompt)
        #expect(!standaloneReq.messages[1].content.contains("Stale unrelated summary."))
    }

    @Test(.timeLimit(.minutes(1))) func fitOrEligibilityDisappearingWhileWaitingOnBudgetNeverLoadsTheModel() async throws {
        let h = try Harness(), backend = Backend()
        defer { try? FileManager.default.removeItem(at: h.root) }
        let id = try await h.add()

        let fits = Mutex(true)
        let checks = Mutex(0)
        let (waiting, onWait) = AsyncStream.makeStream(of: Void.self)
        let service = TitleRefinementService(
            notes: h.notes,
            models: {
                let currentlyFits = fits.withLock { $0 }
                let count = checks.withLock { $0 += 1; return $0 }
                if count == 1 { onWait.yield() }
                return [
                    TitleRefinementModel(
                        id: "tiny", path: .titleOnly, additionalBytes: 229_000_000, consented: true,
                        installed: true, pinned: true, fits: currentlyFits, contextSize: 8192
                    ) {
                        backend.loads.withLock { $0 += 1 }
                        return backend
                    }
                ]
            },
            isSuspended: { [suspended = h.suspended] in suspended.value },
            budget: h.budget
        )

        // Hold the shared native budget so refineAll() blocks after its pre-check.
        try await h.budget.acquire()
        await service.conditionsChanged()
        for await _ in waiting { break }

        // Memory fit disappears before budget is released -> re-check after acquire() must skip loading.
        fits.withLock { $0 = false }
        h.budget.release()
        await service.settle()

        #expect(checks.withLock { $0 } >= 2)
        #expect(backend.loads.withLock { $0 } == 0)
        #expect(backend.calls.withLock { $0 } == 0)
        #expect(await h.title(id) == "Harbor rollout")
    }

    @Test func recordingStartedBeforeCommitDropsRefinedTitle() async throws {
        let h = try Harness()
        defer { try? FileManager.default.removeItem(at: h.root) }
        let id = try await h.add()
        let service = h.service(Backend(onCall: { [notes = h.notes] in
            _ = try await notes.mutate(id) { $0.audio = .live }
        }))
        await service.conditionsChanged(); await service.settle()
        #expect(await h.title(id) == "Harbor rollout")
    }

    @Test func nfcToNfdTranscriptEditBeforeCommitDropsRefinedTitle() async throws {
        let h = try Harness()
        defer { try? FileManager.default.removeItem(at: h.root) }
        let id = try await h.add(draft: "qualità acqua") {
            $0.language = "it-IT"
            $0.transcript = [
                TranscriptSegment(text: "Piano per la qualità acqua.", start: 0, end: 2, speakerID: "a"),
                TranscriptSegment(text: "Rivediamo qualità acqua domani.", start: 2, end: 4, speakerID: "a")
            ]
        }
        let original = try #require(await h.notes.note(id))
        let originalUTF8 = Array(original.transcript[0].text.utf8)
        let backend = Backend("Piano qualità acqua", onCall: { [notes = h.notes] in
            var edited = try #require(await notes.note(id))
            edited.transcript[0].text = "Piano per la qualita\u{300} acqua."
            try await notes.save(edited)
        })
        let service = h.service(backend)
        await service.conditionsChanged(); await service.settle()
        let updated = try #require(await h.notes.note(id))
        #expect(Array(updated.transcript[0].text.utf8) != originalUTF8)
        #expect(updated.title == "qualità acqua")
        #expect(backend.calls.withLock { $0 } == 1)
    }

    @Test func suspensionDuringSecondModelLookupNeverLoadsTheModel() async throws {
        let h = try Harness(), backend = Backend()
        defer { try? FileManager.default.removeItem(at: h.root) }
        let id = try await h.add()

        let lookups = Mutex(0)
        let service = TitleRefinementService(
            notes: h.notes,
            models: { [suspended = h.suspended] in
                let count = lookups.withLock { $0 += 1; return $0 }
                if count == 2 {
                    suspended.set(true)
                }
                return [
                    TitleRefinementModel(
                        id: "tiny", path: .titleOnly, additionalBytes: 229_000_000, consented: true,
                        installed: true, pinned: true, fits: true, contextSize: 8192
                    ) {
                        backend.loads.withLock { $0 += 1 }
                        return backend
                    }
                ]
            },
            isSuspended: { [suspended = h.suspended] in suspended.value },
            budget: h.budget
        )

        await service.conditionsChanged()
        await service.settle()

        #expect(lookups.withLock { $0 } == 2)
        #expect(backend.loads.withLock { $0 } == 0)
        #expect(backend.calls.withLock { $0 } == 0)
        #expect(!h.budget.isHeld)
        #expect(await h.title(id) == "Harbor rollout")
    }

    @Test func invalidMatchingSummaryFallsBackToStandaloneAndValidReplacementRetriesHybrid() async throws {
        let h = try Harness()
        defer { try? FileManager.default.removeItem(at: h.root) }

        let invalidMarkdown = "# Meeting Summary\n\n## Overview\nUnverified broken summary."
        let validMarkdown = "# Meeting Summary\n\n## Overview\nHarbor rollout cutover.\n\n## Key Points\n- Cutover.\n\n## Decisions\nNone.\n\n## Action Items\nNone.\n\n## Open Questions\nNone.\n\n## Next Step\nNone."
        #expect(!LocalLLMSummaryVerifier.verify(invalidMarkdown).ok)
        #expect(LocalLLMSummaryVerifier.verify(validMarkdown).ok)

        let id = try await h.add { note in
            let digest = NoteSummary.transcriptDigest(for: note)
            let invalid = NoteSummary(
                markdown: invalidMarkdown,
                modelId: "gemma-4-e2b@sha",
                generatedAtUtc: "2026-10-08T09:41:00Z",
                transcriptDigest: digest
            )
            note.applySummary(invalid, expectedDigest: digest)
        }
        let initialNote = try #require(await h.notes.note(id))
        #expect(initialNote.currentSummary != nil)
        #expect(TitleRefinementService.verifiedSummary(for: initialNote) == nil)

        let backend = Backend(replyForRequest: { request in
            if request.responseFormat == nil {
                return "Thinking Process: Weekly Sync"
            }
            return #"{"candidates":["Harbor Rollout Plan","Harbor Cutover Plan","Harbor Rollout Schedule"],"best_title":"Harbor Cutover Plan"}"#
        })
        let service = h.service(backend)

        // Matching-digest invalid summary must use standalone and never inject the bad summary into the prompt.
        await service.conditionsChanged(); await service.settle()
        #expect(await h.title(id) == "Harbor rollout")
        #expect(backend.calls.withLock { $0 } == 1)
        let firstReq = try #require(backend.requests.withLock { $0.first })
        #expect(firstReq.responseFormat == nil)
        #expect(firstReq.messages[0].content == LocalLLMTitleEngine.standaloneTitleSystemPrompt)
        #expect(!firstReq.messages[1].content.contains("Unverified broken summary."))

        // Unchanged invalid summary is not retried.
        await service.conditionsChanged(); await service.settle()
        #expect(backend.calls.withLock { $0 } == 1)

        // Replacing with a verifier-valid summary with the identical transcript digest invalidates attempted and uses hybrid.
        let digest = NoteSummary.transcriptDigest(for: initialNote)
        _ = try await h.notes.mutate(id) { note in
            let valid = NoteSummary(
                markdown: validMarkdown,
                modelId: "gemma-4-e2b@sha",
                generatedAtUtc: "2026-10-08T09:42:00Z",
                transcriptDigest: digest
            )
            note.applySummary(valid, expectedDigest: digest)
        }
        await service.conditionsChanged(); await service.settle()
        #expect(backend.calls.withLock { $0 } == 2)
        #expect(await h.title(id) == "Harbor Cutover Plan")
        let secondReq = try #require(backend.requests.withLock { $0.last })
        #expect(secondReq.responseFormat == LocalLLMTitleEngine.refinedTitleSchema)
        #expect(secondReq.messages[1].content.contains("Harbor rollout cutover."))
    }
}
