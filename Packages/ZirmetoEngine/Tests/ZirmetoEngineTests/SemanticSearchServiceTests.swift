import Foundation
import Synchronization
import Testing
@testable import ZirmetoEngine
@testable import ZirmetoNotebook

@Suite struct SemanticSearchServiceTests {
    /// Deterministic in-memory embedding provider for testing Hybrid RRF, preemption, and pressure handling.
    private final class MockEmbeddingProvider: TextEmbeddingProvider, Sendable {
        struct State: Sendable {
            var revision: String?
            var vectorsByKeyword: [String: [Int8]]
            var unloadCount = 0
            var embedPassageCalls = 0
            var embedQueryCalls = 0
            var maxQueryChars: Int = 512
        }

        private let state: Mutex<State>

        init(revision: String? = "89cef0454bc6e723f9f7fc53df0e2c881ba672fd00d8678c02d677f0b1ebee2c",
             vectorsByKeyword: [String: [Int8]] = [:]) {
            self.state = Mutex(State(revision: revision, vectorsByKeyword: vectorsByKeyword))
        }

        var unloadCount: Int { state.withLock { $0.unloadCount } }
        var embedPassageCalls: Int { state.withLock { $0.embedPassageCalls } }
        var embedQueryCalls: Int { state.withLock { $0.embedQueryCalls } }

        func setRevision(_ rev: String?) { state.withLock { $0.revision = rev } }

        func modelRevision() async -> String? {
            state.withLock { $0.revision }
        }

        func passageTokenCount(_ passage: String) async -> Int {
            2 + 8 + passage.split(separator: " ").count
        }

        func embedPassage(_ passage: String) async throws -> [Int8]? {
            state.withLock { s in
                guard s.revision != nil else { return nil }
                s.embedPassageCalls += 1
                return Self.vector(for: passage, table: s.vectorsByKeyword)
            }
        }

        func embedQuery(_ query: String) async throws -> [Int8]? {
            state.withLock { s in
                guard s.revision != nil else { return nil }
                guard query.count <= s.maxQueryChars else { return nil }
                s.embedQueryCalls += 1
                return Self.vector(for: query, table: s.vectorsByKeyword)
            }
        }

        func unload() async {
            state.withLock { $0.unloadCount += 1 }
        }

        private static func vector(for text: String, table: [String: [Int8]]) -> [Int8] {
            let lower = text.lowercased()
            for (keyword, vec) in table where lower.contains(keyword) {
                return vec
            }
            // Orthogonal default vector
            var fallback = [Int8](repeating: 0, count: SemanticSearchContract.mrlDimension)
            fallback[255] = 127
            return fallback
        }
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zirmeto-semsearch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func basisVector(index: Int, value: Int8 = 127) -> [Int8] {
        var v = [Int8](repeating: 0, count: SemanticSearchContract.mrlDimension)
        v[index] = value
        return v
    }

    private func makeNote(
        title: String,
        date: String? = "2026-12-09",
        segments: [TranscriptSegment],
        speakers: [NoteSpeaker] = [],
        merges: [String: String]? = nil,
        trashedAt: Date? = nil
    ) -> Note {
        var note = Note(title: title, createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        note.status = .ready
        note.transcript = segments
        note.speakers = speakers
        note.trashedAt = trashedAt
        if let date {
            note.meetingTime = .local("\(date)T10:00:00")
        } else {
            note.meetingTime = .unknown
        }
        if let merges {
            var version = TranscriptVersion(kind: .transcription, segments: segments, speakers: speakers, language: "en")
            version.speakerMerges = merges
            note.versions = [version]
            note.selectedVersionID = version.id
        }
        return note
    }

    @Test func cacheAtomicPublishStaleKeyRejectionCorruptionDiscardAndEviction() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = try SemanticSearchCache(directory: dir)
        let values = try cache.directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)

        let passage = SemanticPassage(
            recordingID: "rec-1",
            ordinal: 0,
            speakerID: "spk_1",
            turnIDs: [0],
            positions: [0, 1],
            text: "budget review",
            startMs: 0,
            endMs: 1000,
            denseEligible: true
        )
        let record = CachedRecordingIndex(
            recordingID: "rec-1",
            embedKey: "key-v1",
            passages: [passage],
            vectorSlots: [0],
            packedVectors: basisVector(index: 0)
        )

        // Publish skipped if recording disappeared or key changed mid-build.
        #expect(try cache.publish(record, verifyCurrentKey: { false }) == false)
        #expect(cache.load(recordingID: "rec-1", expectedEmbedKey: "key-v1") == nil)

        // Publish succeeds when key matches.
        #expect(try cache.publish(record, verifyCurrentKey: { true }) == true)
        #expect(cache.load(recordingID: "rec-1", expectedEmbedKey: "key-v1") == record)

        // Never serve a prior generation when expected EmbedKey changes.
        #expect(cache.load(recordingID: "rec-1", expectedEmbedKey: "key-v2") == nil)

        // Corrupt the file on disk: load must discard it and return nil.
        let fileURL = cache.fileURL(for: "rec-1")
        try Data("corrupted-bytes".utf8).write(to: fileURL)
        #expect(cache.load(recordingID: "rec-1", expectedEmbedKey: "key-v1") == nil)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        // Re-publish and evict.
        #expect(try cache.publish(record, verifyCurrentKey: { true }) == true)
        cache.evict(recordingID: "rec-1")
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test func hybridRRFFindsDenseOnlySemanticMatchAndRespectsLiveMetadata() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let financeVec = basisVector(index: 1)
        let provider = MockEmbeddingProvider(vectorsByKeyword: [
            "budget": financeVec,
            "expenditure": financeVec,
            "quarterly": financeVec,
        ])
        let cache = try SemanticSearchCache(directory: dir)
        let service = SemanticSearchService(cache: cache, embedder: provider)

        // Note A uses "expenditure" (no lexical match for "budget", but dense cosine == 1.0).
        let noteA = makeNote(
            title: "Finance",
            date: "2026-12-08",
            segments: [TranscriptSegment(text: "quarterly expenditure review", start: 0, end: 2, speakerID: "old")],
            speakers: [NoteSpeaker(id: "S", name: "Sam"), NoteSpeaker(id: "old", name: "Old")],
            merges: ["old": "S"]
        )
        // Note B uses "budget" (matches both lexical and dense -> ranks above dense-only).
        let noteB = makeNote(
            title: "Planning",
            date: "2026-12-09",
            segments: [TranscriptSegment(text: "budget forecast", start: 0, end: 2, speakerID: "S")],
            speakers: [NoteSpeaker(id: "S", name: "Sam")]
        )
        // Note C is trashed -> must be excluded.
        let noteC = makeNote(
            title: "Deleted",
            date: "2026-12-09",
            segments: [TranscriptSegment(text: "budget secret", start: 0, end: 2, speakerID: "S")],
            speakers: [NoteSpeaker(id: "S", name: "Sam")],
            trashedAt: Date()
        )

        await service.indexNow([noteA, noteB, noteC])

        // Hybrid query "budget" finds BOTH Note B (lexical + dense) and Note A (dense-only), excludes Note C.
        let allHits = await service.searchPassages(query: "budget", notes: [noteA, noteB, noteC])
        #expect(allHits.map(\.noteID) == [noteB.id, noteA.id])
        #expect(allHits[0].lexicalRank == 1 && allHits[0].denseRank != nil)
        #expect(allHits[1].lexicalRank == nil && allHits[1].denseRank != nil)

        // Speaker filter resolves D24 merge ("old" -> "S") live without rebuilding cache.
        let speakerHits = await service.searchPassages(
            query: "budget",
            speaker: SemanticSpeakerFilter(recordingID: noteA.id.uuidString, id: "S"),
            notes: [noteA, noteB]
        )
        #expect(speakerHits.map(\.noteID) == [noteA.id])
        #expect(speakerHits[0].resolvedSpeakerID == "S")

        // Marking speaker S as background takes effect immediately on the next query without cache rebuild.
        var noteABackground = noteA
        noteABackground.speakers = [NoteSpeaker(id: "S", name: "Sam", background: true), NoteSpeaker(id: "old", name: "Old")]
        let afterBackground = await service.searchPassages(
            query: "budget",
            speaker: SemanticSpeakerFilter(recordingID: noteA.id.uuidString, id: "S"),
            notes: [noteABackground, noteB]
        )
        #expect(afterBackground.isEmpty)

        // Date bounds filter inclusively and reject reversed bounds.
        let dec8Only = await service.searchPassages(
            query: "budget",
            dateFrom: "2026-12-08",
            dateTo: "2026-12-08",
            notes: [noteA, noteB]
        )
        #expect(dec8Only.map(\.noteID) == [noteA.id])
        let reversed = await service.searchPassages(
            query: "budget",
            dateFrom: "2026-12-10",
            dateTo: "2026-12-08",
            notes: [noteA, noteB]
        )
        #expect(reversed.isEmpty)
    }

    @Test func lexicalOnlyRemainsSearchableWhenModelUnavailableOrSuspended() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Model unavailable (revision == nil, e.g. before q4 dist publication).
        let provider = MockEmbeddingProvider(revision: nil)
        let cache = try SemanticSearchCache(directory: dir)
        let service = SemanticSearchService(cache: cache, embedder: provider)

        let note = makeNote(
            title: "Standup",
            segments: [TranscriptSegment(text: "delivery slips to Thursday", start: 0, end: 2, speakerID: "spk_1")],
            speakers: [NoteSpeaker(id: "spk_1", name: "Ada")]
        )

        let hits = await service.searchPassages(query: "deliv", notes: [note])
        #expect(hits.map(\.noteID) == [note.id])
        #expect(hits[0].lexicalRank == 1)
        #expect(hits[0].denseRank == nil)
        #expect(provider.embedQueryCalls == 0)
    }

    /// The launch shows the notes before the model's check ends.
    @Test(.timeLimit(.minutes(1))) func notesListedBeforeTheModelIsReadyAreIndexedOnceItIs() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let vector = basisVector(index: 3)
        let provider = MockEmbeddingProvider(revision: nil, vectorsByKeyword: ["delivery": vector, "shipping": vector])
        let service = try SemanticSearchService(cache: SemanticSearchCache(directory: dir), embedder: provider)
        let note = makeNote(
            title: "Standup",
            segments: [TranscriptSegment(text: "delivery slips to Thursday", start: 0, end: 2, speakerID: "spk_1")]
        )
        await service.indexNow([note])
        #expect(await service.searchPassages(query: "shipping", notes: [note]).isEmpty)
        #expect(provider.embedPassageCalls == 0 && provider.embedQueryCalls == 0)

        provider.setRevision(ModelCatalog.semanticSearchRevision)
        await service.modelAvailabilityChanged()
        while await service.searchPassages(query: "shipping", notes: [note]).isEmpty { await Task.yield() }
        #expect(provider.embedPassageCalls == 1)
    }

    @Test func preemptionAndThermalPressureSuspendAndReleaseSessionMemory() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let thermal = Mutex(ProcessInfo.ThermalState.nominal)
        let provider = MockEmbeddingProvider()
        let cache = try SemanticSearchCache(directory: dir)
        let service = SemanticSearchService(
            cache: cache,
            embedder: provider,
            pressure: SemanticIndexPressure(thermalState: { thermal.withLock { $0 } })
        )

        let note = makeNote(
            title: "Architecture",
            segments: [TranscriptSegment(text: "vector cosine ranking", start: 0, end: 2, speakerID: "spk_1")],
            speakers: [NoteSpeaker(id: "spk_1", name: "Ada")]
        )

        // Preempting for ASR/diarization immediately unloads the embedding session.
        await service.beginPreemption()
        #expect(await service.isSuspended == true)
        #expect(provider.unloadCount >= 1)

        // While preempted, indexNow yields without calling embedPassage, and lexical search still works.
        await service.indexNow([note])
        #expect(provider.embedPassageCalls == 0)
        let lexHits = await service.searchPassages(query: "cosine", notes: [note])
        #expect(lexHits.map(\.noteID) == [note.id])
        #expect(lexHits[0].denseRank == nil)

        // Release preemption -> thermal serious still keeps indexing suspended.
        thermal.withLock { $0 = .serious }
        await service.endPreemption()
        #expect(await service.isSuspended == true)
        await service.indexNow([note])
        #expect(provider.embedPassageCalls == 0)

        // Thermal returns to nominal -> indexing proceeds and publishes dense vectors.
        thermal.withLock { $0 = .nominal }
        await service.pressureChanged()
        await service.indexNow([note])
        #expect(provider.embedPassageCalls == 1)
        let hybridHits = await service.searchPassages(query: "cosine", notes: [note])
        #expect(hybridHits.map(\.noteID) == [note.id])
        #expect(hybridHits[0].lexicalRank == 1 && hybridHits[0].denseRank == 1)
    }

    @Test @MainActor func libraryScreenModelSurfacesSemanticDenseHitsOffMainActor() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let financeVec = basisVector(index: 3)
        let provider = MockEmbeddingProvider(vectorsByKeyword: [
            "budget": financeVec,
            "expenditure": financeVec,
        ])
        let cache = try SemanticSearchCache(directory: dir)
        let service = SemanticSearchService(cache: cache, embedder: provider)

        let note = makeNote(
            title: "Q4 Notes",
            segments: [TranscriptSegment(text: "quarterly expenditure review", start: 0, end: 2, speakerID: "spk_1")],
            speakers: [NoteSpeaker(id: "spk_1", name: "Ada")]
        )
        await service.indexNow([note])

        struct ImmediateClock: AppClock {
            let now = Date(timeIntervalSince1970: 1_700_000_000)
            func sleep(for duration: Duration) async throws {}
        }

        let model = LibraryScreenModel(ports: .init(
            notes: { [note] },
            loading: { false },
            unavailable: { false },
            processing: { ProcessingState() },
            phase: { _ in nil },
            install: { nil },
            recording: { .idle },
            finishing: { nil },
            transcribe: { _, _ in .queued(changed: false) },
            startOver: { _ in .queued(changed: false) },
            stop: { _ in },
            dequeue: { _ in },
            update: { _, _ in },
            trash: { _ in },
            speakerModelsReady: { false },
            semanticSearch: service,
            clock: ImmediateClock(),
            calendar: Calendar(identifier: .gregorian)
        ))

        model.query = "budget"
        await model.settle()
        #expect(model.content.results?.map(\.id) == [note.id])
    }

    /// Event gate with zero wall-clock sleeps (BUG-CLASSES #17).
    private final class AsyncGate: Sendable {
        private struct State {
            var opened = false
            var waiters: [CheckedContinuation<Void, Never>] = []
        }
        private let state = Mutex(State())

        func open() {
            let toResume: [CheckedContinuation<Void, Never>] = state.withLock { s in
                guard !s.opened else { return [] }
                s.opened = true
                let list = s.waiters
                s.waiters.removeAll()
                return list
            }
            for cont in toResume { cont.resume() }
        }

        func wait() async {
            await withCheckedContinuation { cont in
                let shouldResume = state.withLock { s -> Bool in
                    if s.opened { return true }
                    s.waiters.append(cont)
                    return false
                }
                if shouldResume { cont.resume() }
            }
        }
    }

    /// Gated embedding provider allowing deterministic pause/resume on token counting or passage embedding.
    private final class GatedEmbeddingProvider: TextEmbeddingProvider, Sendable {
        struct State: Sendable {
            var revision: String?
            var tokenCountCalls = 0
            var embedPassageCalls = 0
            var embeddedPassages: [String] = []
            var unloadCount = 0
            var gateFirstTokenCount = false
            var gateFirstEmbed = false
            var waitTargetPassages: Set<String> = []
        }

        private let state: Mutex<State>
        private let tokenCounter: @Sendable (String) -> Int
        private let vectorForText: @Sendable (String) -> [Int8]
        let firstTokenCountEntered = AsyncGate()
        let firstTokenCountRelease = AsyncGate()
        let firstEmbedEntered = AsyncGate()
        let firstEmbedRelease = AsyncGate()
        let targetPassagesEmbedded = AsyncGate()

        init(
            revision: String? = "89cef0454bc6e723f9f7fc53df0e2c881ba672fd00d8678c02d677f0b1ebee2c",
            gateFirstTokenCount: Bool = false,
            gateFirstEmbed: Bool = false,
            waitTargetPassages: Set<String> = [],
            tokenCounter: @escaping @Sendable (String) -> Int = { 2 + 8 + $0.split(separator: " ").count },
            vectorForText: @escaping @Sendable (String) -> [Int8] = { _ in
                var v = [Int8](repeating: 0, count: SemanticSearchContract.mrlDimension)
                v[0] = 127
                return v
            }
        ) {
            self.state = Mutex(State(
                revision: revision,
                gateFirstTokenCount: gateFirstTokenCount,
                gateFirstEmbed: gateFirstEmbed,
                waitTargetPassages: waitTargetPassages
            ))
            self.tokenCounter = tokenCounter
            self.vectorForText = vectorForText
        }

        var tokenCountCalls: Int { state.withLock { $0.tokenCountCalls } }
        var embedPassageCalls: Int { state.withLock { $0.embedPassageCalls } }
        var embeddedPassages: [String] { state.withLock { $0.embeddedPassages } }
        var unloadCount: Int { state.withLock { $0.unloadCount } }

        func modelRevision() async -> String? {
            state.withLock { $0.revision }
        }

        func passageTokenCount(_ passage: String) async -> Int {
            let shouldGate = state.withLock { s -> Bool in
                s.tokenCountCalls += 1
                if s.gateFirstTokenCount {
                    s.gateFirstTokenCount = false
                    return true
                }
                return false
            }
            if shouldGate {
                firstTokenCountEntered.open()
                await firstTokenCountRelease.wait()
            }
            return tokenCounter(passage)
        }

        func embedPassage(_ passage: String) async throws -> [Int8]? {
            let shouldGate = state.withLock { s -> Bool in
                s.embedPassageCalls += 1
                if s.gateFirstEmbed {
                    s.gateFirstEmbed = false
                    return true
                }
                return false
            }
            if shouldGate {
                firstEmbedEntered.open()
                await firstEmbedRelease.wait()
            }
            let count = tokenCounter(passage)
            guard count <= SemanticSearchContract.maxInputTokens else { return nil }
            let allTargetsHit = state.withLock { s -> Bool in
                s.embeddedPassages.append(passage)
                guard !s.waitTargetPassages.isEmpty else { return false }
                return s.waitTargetPassages.isSubset(of: Set(s.embeddedPassages))
            }
            if allTargetsHit {
                targetPassagesEmbedded.open()
            }
            return vectorForText(passage)
        }

        func embedQuery(_ query: String) async throws -> [Int8]? {
            vectorForText(query)
        }

        func unload() async {
            state.withLock { $0.unloadCount += 1 }
        }
    }

    @Test @MainActor func audioWorkLeaseBlocksSearchesAndNoteUpdatesUntilJobEndsOrCancels() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let financeVec = basisVector(index: 5)
        let provider = MockEmbeddingProvider(vectorsByKeyword: [
            "budget": financeVec,
            "expenditure": financeVec,
        ])
        let cache = try SemanticSearchCache(directory: dir)
        let service = SemanticSearchService(cache: cache, embedder: provider)

        let harness = try QueueHarness(
            onBeginAudioWork: { await service.beginPreemption() },
            onEndAudioWork: { await service.endPreemption() }
        )
        defer { try? FileManager.default.removeItem(at: harness.root) }
        try await harness.start()

        let jobNoteID = try await harness.note("Audio job")
        let searchableNote = makeNote(
            title: "Finance",
            segments: [TranscriptSegment(text: "quarterly expenditure review", start: 0, end: 2, speakerID: "spk_1")],
            speakers: [NoteSpeaker(id: "spk_1", name: "Ada")]
        )

        // Start a transcription job -> holds the preemption lease for its entire lifetime.
        _ = await harness.coordinator.transcribe(jobNoteID)
        let run1 = try await harness.run(0)
        #expect(await service.isSuspended == true)
        #expect(provider.unloadCount >= 1)

        // While the audio-work lease is held, syncNotes and searchPassages MUST NOT load/invoke the embedder.
        await service.syncNotes([searchableNote])
        let lexHits = await service.searchPassages(query: "expenditure", notes: [searchableNote])
        #expect(lexHits.map(\.noteID) == [searchableNote.id])
        #expect(lexHits[0].denseRank == nil)
        #expect(provider.embedPassageCalls == 0)
        #expect(provider.embedQueryCalls == 0)

        // End the job via cancellation/pause -> lease MUST be released on cancellation path too.
        _ = harness.coordinator.stop(jobNoteID)
        run1.finish(.paused(.user))
        await harness.coordinator.awaitIdle()

        #expect(await service.isSuspended == false)
        // Queued syncNotes work resumes once the lease releases and publishes dense vectors.
        try await harness.waitUntil("dense indexing completes after lease release") {
            provider.embedPassageCalls >= 1
        }
        let hybridHits = await service.searchPassages(query: "budget", notes: [searchableNote])
        #expect(hybridHits.map(\.noteID) == [searchableNote.id])
        #expect(hybridHits[0].denseRank == 1)
    }

    @Test func syncNotesDuringActiveIndexingDrainsNewerGenerationAndPublishesUpdatedAndAddedNotes() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let v2Vec = basisVector(index: 7)
        let newVec = basisVector(index: 8)
        let provider = GatedEmbeddingProvider(
            gateFirstEmbed: true,
            waitTargetPassages: ["updated fiscal plan", "newly imported roadmap"],
            vectorForText: { text in
                let lower = text.lowercased()
                if lower.contains("updated") || lower.contains("fiscal") { return v2Vec }
                if lower.contains("roadmap") || lower.contains("milestone") { return newVec }
                var fallback = [Int8](repeating: 0, count: SemanticSearchContract.mrlDimension)
                fallback[255] = 127
                return fallback
            }
        )
        let cache = try SemanticSearchCache(directory: dir)
        let service = SemanticSearchService(cache: cache, embedder: provider)

        let noteV1 = makeNote(
            title: "Editable",
            segments: [TranscriptSegment(text: "initial draft text", start: 0, end: 2, speakerID: "spk_1")],
            speakers: [NoteSpeaker(id: "spk_1", name: "Ada")]
        )
        var noteV2 = noteV1
        noteV2.transcript = [TranscriptSegment(text: "updated fiscal plan", start: 0, end: 2, speakerID: "spk_1")]

        let noteNew = makeNote(
            title: "Imported",
            segments: [TranscriptSegment(text: "newly imported roadmap", start: 0, end: 2, speakerID: "spk_2")],
            speakers: [NoteSpeaker(id: "spk_2", name: "Grace")]
        )

        // Kick off background indexing of noteV1 and wait until embedPassage is mid-flight.
        await service.syncNotes([noteV1])
        await provider.firstEmbedEntered.wait()

        // While noteV1 is mid-embed, mutate noteV1 -> noteV2 and add noteNew.
        await service.syncNotes([noteV2, noteNew])

        // Release the gate; the indexing task must reject stale noteV1 publication AND drain generation 2.
        provider.firstEmbedRelease.open()
        await provider.targetPassagesEmbedded.wait()

        // Ensure indexNow settles with no lost updates and both latest notes return dense hits.
        let hitsV2 = await service.searchPassages(query: "fiscal", notes: [noteV2, noteNew])
        #expect(hitsV2.first?.noteID == noteV2.id)
        #expect(hitsV2.first?.denseRank != nil)

        let hitsNew = await service.searchPassages(query: "milestone", notes: [noteV2, noteNew])
        #expect(hitsNew.first?.noteID == noteNew.id)
        #expect(hitsNew.first?.denseRank == 1)
    }

    @Test func preemptionDuringTokenCountingAbortsChunkingPromptly() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let provider = GatedEmbeddingProvider(gateFirstTokenCount: true)
        let cache = try SemanticSearchCache(directory: dir)
        let service = SemanticSearchService(cache: cache, embedder: provider)

        // Build a note with 10 distinct speaker turns (10 passages).
        let segments = (0..<10).map { i in
            TranscriptSegment(
                text: "passage number \(i) spoken text",
                start: Double(i * 3),
                end: Double(i * 3 + 2),
                speakerID: "spk_\(i)"
            )
        }
        let note = makeNote(title: "Multi-turn", segments: segments)

        await service.syncNotes([note])
        await provider.firstTokenCountEntered.wait()

        // Trigger preemption while the 1st token count is paused, then release the 1st token count.
        let preemptTask = Task { await service.beginPreemption() }
        await Task.yield()
        provider.firstTokenCountRelease.open()
        await preemptTask.value

        // Chunking must abort immediately after the 1st token count (never continuing through all 10 passages).
        #expect(provider.tokenCountCalls == 1)
        #expect(provider.embedPassageCalls == 0)
        #expect(provider.unloadCount >= 1)

        // Ending preemption resumes and indexes all 10 passages.
        await service.endPreemption()
        await service.indexNow([note])
        #expect(provider.embedPassageCalls == 10)
    }

    @Test func overflowRechunkingEnforcesExactTokenBudgetForContextualAndNonTenOverheadTokenizers() async throws {
        // Case A: Non-ten-token prompt overhead (480 tokens) + 10 tokens per word -> max 3 words (510 <= 512).
        do {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }

            let matchVec = basisVector(index: 9)
            let provider = GatedEmbeddingProvider(
                tokenCounter: { text in
                    let words = text.split(separator: " ").count
                    return 480 + words * 10
                },
                vectorForText: { _ in matchVec }
            )
            let cache = try SemanticSearchCache(directory: dir)
            let service = SemanticSearchService(cache: cache, embedder: provider)

            let note = makeNote(
                title: "High overhead",
                segments: [TranscriptSegment(text: "w1 w2 w3 w4 w5 w6", start: 0, end: 6, speakerID: "spk_1")]
            )
            await service.indexNow([note])

            // Must split into two 3-word passages, both <= 512 tokens, both embedded with dense vectors.
            #expect(provider.embeddedPassages == ["w1 w2 w3", "w4 w5 w6"])
            let hits = await service.searchPassages(query: "semantic", notes: [note])
            #expect(hits.count == 2)
            #expect(hits.allSatisfy { $0.denseRank != nil })
        }

        // Case B: Contextual tokenization where single words fit (170 tokens), but "alpha beta" expands to 520 > 512.
        do {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }

            let alphaVec = basisVector(index: 10)
            let betaVec = basisVector(index: 11)
            let provider = GatedEmbeddingProvider(
                tokenCounter: { text in
                    if text.contains("alpha beta") { return 520 }
                    let words = text.split(separator: " ").count
                    return 20 + words * 150
                },
                vectorForText: { text in
                    if text.contains("alpha") || text.contains("first") { return alphaVec }
                    if text.contains("beta") || text.contains("second") { return betaVec }
                    var fallback = [Int8](repeating: 0, count: SemanticSearchContract.mrlDimension)
                    fallback[255] = 127
                    return fallback
                }
            )
            let cache = try SemanticSearchCache(directory: dir)
            let service = SemanticSearchService(cache: cache, embedder: provider)

            let note = makeNote(
                title: "Contextual BPE",
                segments: [TranscriptSegment(text: "alpha beta", start: 0, end: 2, speakerID: "spk_1")]
            )
            await service.indexNow([note])

            // Exact prefix counting splits "alpha" and "beta" so neither passage exceeds 512 tokens.
            #expect(provider.embeddedPassages == ["alpha", "beta"])
            let alphaHits = await service.searchPassages(query: "first", notes: [note])
            #expect(alphaHits.first?.text == "alpha")
            #expect(alphaHits.first?.denseRank == 1)
            let betaHits = await service.searchPassages(query: "second", notes: [note])
            #expect(betaHits.first?.text == "beta")
            #expect(betaHits.first?.denseRank == 1)
        }
    }

    @Test func backgroundSuspensionHoldsLeaseUntilForegroundActivationWithoutRestarting() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let targetVec = basisVector(index: 12)
        let provider = GatedEmbeddingProvider(
            gateFirstEmbed: true,
            waitTargetPassages: [
                "passage number 0 spoken text",
                "passage number 1 spoken text",
                "passage number 2 spoken text",
                "passage number 3 spoken text",
                "added while backgrounded"
            ],
            vectorForText: { _ in targetVec }
        )
        let cache = try SemanticSearchCache(directory: dir)
        let service = SemanticSearchService(cache: cache, embedder: provider)

        let segments = (0..<4).map { i in
            TranscriptSegment(
                text: "passage number \(i) spoken text",
                start: Double(i * 3),
                end: Double(i * 3 + 2),
                speakerID: "spk_\(i)"
            )
        }
        let note1 = makeNote(title: "Active", segments: segments)
        let note2 = makeNote(
            title: "Queued in background",
            segments: [TranscriptSegment(text: "added while backgrounded", start: 0, end: 2, speakerID: "spk_9")]
        )

        // Start background indexing and pause mid-way through the 1st passage embedding.
        await service.syncNotes([note1])
        await provider.firstEmbedEntered.wait()

        // Move to background while passage 0 is mid-embed, then release passage 0.
        let bgTask = Task { await service.enterBackground() }
        await Task.yield()
        provider.firstEmbedRelease.open()
        await bgTask.value

        // Background lease MUST stay held and MUST NOT restart indexing on cancellation cleanup.
        #expect(await service.isSuspended == true)
        #expect(provider.embedPassageCalls == 1)
        #expect(provider.unloadCount >= 1)

        // Subsequent library updates while backgrounded MUST NOT start overlapping inference passes.
        await service.syncNotes([note1, note2])
        await service.indexNow([note1, note2])
        #expect(provider.embedPassageCalls == 1)

        // Foreground activation releases the background lease and completes all pending passages.
        await service.becameActive()
        #expect(await service.isSuspended == false)
        await provider.targetPassagesEmbedded.wait()

        let hits = await service.searchPassages(query: "semantic", notes: [note1, note2])
        #expect(hits.contains { $0.noteID == note2.id && $0.denseRank != nil })
    }

    @Test func persistentInferenceFailureStopsAutomaticRetryLoopAndRecoversOnExplicitTrigger() async throws {
        enum SyntheticInferenceError: Error { case sessionFailed }

        final class FailingEmbeddingProvider: TextEmbeddingProvider, Sendable {
            struct State: Sendable {
                var shouldFail = true
                var embedPassageCalls = 0
                var unloadCount = 0
            }
            private let state = Mutex(State())
            private let vector: [Int8]

            init(vector: [Int8]) {
                self.vector = vector
            }

            var embedPassageCalls: Int { state.withLock { $0.embedPassageCalls } }
            var unloadCount: Int { state.withLock { $0.unloadCount } }
            func setShouldFail(_ fail: Bool) { state.withLock { $0.shouldFail = fail } }

            func modelRevision() async -> String? {
                "89cef0454bc6e723f9f7fc53df0e2c881ba672fd00d8678c02d677f0b1ebee2c"
            }

            func passageTokenCount(_ passage: String) async -> Int {
                2 + 8 + passage.split(separator: " ").count
            }

            func embedPassage(_ passage: String) async throws -> [Int8]? {
                let fail = state.withLock { s -> Bool in
                    s.embedPassageCalls += 1
                    return s.shouldFail
                }
                if fail { throw SyntheticInferenceError.sessionFailed }
                return vector
            }

            func embedQuery(_ query: String) async throws -> [Int8]? {
                let fail = state.withLock { $0.shouldFail }
                if fail { throw SyntheticInferenceError.sessionFailed }
                return vector
            }

            func unload() async {
                state.withLock { $0.unloadCount += 1 }
            }
        }

        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let matchVec = basisVector(index: 13)
        let provider = FailingEmbeddingProvider(vector: matchVec)
        let cache = try SemanticSearchCache(directory: dir)
        let service = SemanticSearchService(cache: cache, embedder: provider)

        let note = makeNote(
            title: "Resilient",
            segments: [TranscriptSegment(text: "persistent inference failure", start: 0, end: 2, speakerID: "spk_1")]
        )

        // Persistent inference error must unload, stop retrying the failed generation, and let indexNow return promptly.
        await service.indexNow([note])
        #expect(provider.embedPassageCalls == 1)
        #expect(provider.unloadCount >= 1)

        // Lexical search remains available while dense indexing is halted after failure.
        let lexHits = await service.searchPassages(query: "persistent", notes: [note])
        #expect(lexHits.map(\.noteID) == [note.id])
        #expect(lexHits[0].lexicalRank == 1)
        #expect(lexHits[0].denseRank == nil)

        // Explicit recovery resumes indexing once the provider is healthy again.
        provider.setShouldFail(false)
        await service.retryIndexing()
        await service.indexNow([note])
        #expect(provider.embedPassageCalls == 2)
        let denseHits = await service.searchPassages(query: "semantic", notes: [note])
        #expect(denseHits.map(\.noteID) == [note.id])
        #expect(denseHits[0].denseRank == 1)
    }
}
