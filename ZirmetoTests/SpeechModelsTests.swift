import XCTest
import Synchronization
import Observation
import ZirmetoEngine
import ZirmetoEngineTesting
import ZirmetoInference
import ZirmetoNotebook
import ZirmetoWhistle
@testable import Zirmeto

@MainActor final class SpeechModelsTests: XCTestCase {
    private struct Files: Sendable { var installed = true; var verified = false }
    private let accepted = WhistleCapability(arm64: true, operatingSystemSupported: true, bundleVerified: true,
                                            pipelineAccepted: true, deviceAccepted: true)

    func testSettingsSelectionReadsPublishedFactsWithoutProbingFiles() async throws {
        let suite = "zirmeto.settings-models.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let probes = Mutex(0)
        let store = SpeechModelsStore(root: FileManager.default.temporaryDirectory, defaults: defaults,
            storage: FakeStorage(), whistle: accepted, parakeetLinked: true, platform: .iOS26,
            physicalMemory: 6 << 30, availableMemory: { ParakeetMemory.beforeLoadBytes },
            installed: { probes.withLock { $0 += 1 }; return true },
            verified: { probes.withLock { $0 += 1 }; return true }, verify: { true })
        XCTAssertEqual(store.displayRecognizer, .parakeet)
        XCTAssertFalse(store.canChooseParakeet)
        XCTAssertEqual(probes.withLock { $0 }, 0)
        store.refresh()
        await store.settleVerification()
        let reads = probes.withLock { $0 }
        XCTAssertEqual(store.displayRecognizer, .parakeet)
        XCTAssertTrue(store.canChooseParakeet)
        store.choose(.parakeet)
        XCTAssertEqual(store.displayRecognizer, .parakeet)
        XCTAssertEqual(probes.withLock { $0 }, reads, "Rendering and choosing use published facts")
    }

    func testRoutineRefreshNeverFlashesCheckingOrDismissesThePromotion() async throws {
        for installed in [false, true] {
            let suite = "zirmeto.precheck.\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let store = SpeechModelsStore(root: FileManager.default.temporaryDirectory, defaults: defaults,
                storage: FakeStorage(), whistle: accepted, parakeetLinked: true, platform: .iOS26,
                physicalMemory: 6 << 30, availableMemory: { ParakeetMemory.beforeLoadBytes },
                installed: { installed }, verified: { installed }, verify: { XCTFail("No hashing needed"); return false })
            await store.verifyInstalledSpeech()
            XCTAssertEqual(store.promotionVisible, installed)
            if installed { store.markPromotionShown() } // The visible banner's .task has run; it must stay visible.
            var states: [ParakeetInstallation] = [], promotions: [Bool] = []
            store.onChange = { states.append(store.installation); promotions.append(store.promotionVisible) }
            for _ in 0..<3 {
                store.refresh()
                XCTAssertEqual(store.displayRecognizer, .parakeet)
                await store.settleVerification()
            }
            XCTAssertEqual(states, Array(repeating: installed ? .verified : .missing, count: 3))
            XCTAssertEqual(promotions, Array(repeating: installed, count: 3))
        }
    }

    func testAnInstallSupersedesAFilePrecheckAndKeepsItsProgressUntilIdle() async throws {
        for finishesDuringPrecheck in [false, true] {
            let suite = "zirmeto.install-precheck.\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let started = expectation(description: "precheck started"), release = DispatchSemaphore(value: 0)
            defer { release.signal() }
            let calls = Mutex(0), files = Mutex(false)
            let store = SpeechModelsStore(root: FileManager.default.temporaryDirectory, defaults: defaults,
                storage: FakeStorage(), whistle: accepted, parakeetLinked: true, platform: .iOS26,
                physicalMemory: 6 << 30, availableMemory: { ParakeetMemory.beforeLoadBytes },
                installed: {
                    let first = calls.withLock { $0 += 1; return $0 == 1 }
                    if first { started.fulfill(); release.wait(); return false }
                    return files.withLock { $0 }
                }, verified: { files.withLock { $0 } }, verify: { XCTFail("No hashing needed"); return false })
            store.refresh()
            await fulfillment(of: [started], timeout: 30)
            store.installerChanged(.installing(parts: [.speech], progress: nil, waiters: 1, speech: ModelCatalog.parakeet))
            var states: [ParakeetInstallation] = []
            store.onChange = { states.append(store.installation) }
            if finishesDuringPrecheck {
                files.withLock { $0 = true }
                store.installerChanged(.idle) // The pending precheck must be replaced once it returns.
            }
            release.signal()
            await store.settleVerification()
            if finishesDuringPrecheck {
                XCTAssertEqual(states, [.verified])
                XCTAssertEqual(calls.withLock { $0 }, 2)
                continue
            }
            store.refresh()
            await store.settleVerification()
            XCTAssertEqual(store.installation, .installing)
            XCTAssertEqual(calls.withLock { $0 }, 1, "An active install is never probed by a Settings refresh")
            XCTAssertTrue(states.isEmpty, "The stale missing result must not replace download progress")
            files.withLock { $0 = true }
            store.installerChanged(.idle)
            await store.settleVerification()
            XCTAssertEqual(states, [.verified])
            XCTAssertEqual(store.displayRecognizer, .parakeet)
        }
    }

    func testTransientVerificationFailureCanRetryWithoutDownloadingAndNeverProbesOnMain() async throws {
        let suite = "zirmeto.retry.\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let checked = Mutex(false), attempts = Mutex(0), mainProbes = Mutex(0)
        let store = SpeechModelsStore(root: FileManager.default.temporaryDirectory, defaults: defaults,
            storage: FakeStorage(), whistle: accepted, parakeetLinked: true, platform: .iOS26,
            physicalMemory: 6 << 30, availableMemory: { ParakeetMemory.beforeLoadBytes },
            installed: { if Thread.isMainThread { mainProbes.withLock { $0 += 1 } }; return true },
            verified: { if Thread.isMainThread { mainProbes.withLock { $0 += 1 } }; return checked.withLock { $0 } },
            verify: {
                let attempt = attempts.withLock { $0 += 1; return $0 }
                if attempt == 1 { throw CocoaError(.fileReadUnknown) }
                checked.withLock { $0 = true }; return true
            })
        store.refresh()
        await store.settleVerification()
        XCTAssertEqual(store.installation, .unavailable)
        store.refresh()
        await store.settleVerification()
        XCTAssertEqual(store.installation, .verified)
        XCTAssertEqual(attempts.withLock { $0 }, 2)
        XCTAssertEqual(mainProbes.withLock { $0 }, 0)
    }

    func testDelayedWhistleVerificationInvalidatesSettingsWhileParakeetIsStillChecking() async throws {
        let suite = "zirmeto.bundle.\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var cold = accepted; cold.bundleVerified = false
        let bundle = AsyncStream<Bool>.makeStream()
        let hashing = expectation(description: "Parakeet hashing"), release = DispatchSemaphore(value: 0)
        defer { release.signal(); bundle.continuation.finish() }
        let store = SpeechModelsStore(root: FileManager.default.temporaryDirectory, defaults: defaults,
            storage: FakeStorage(), whistle: cold, parakeetLinked: true, platform: .iOS26,
            physicalMemory: 6 << 30, availableMemory: { ParakeetMemory.beforeLoadBytes },
            installed: { true }, verified: { false }, verify: { hashing.fulfill(); release.wait(); return false },
            verifyBundle: { for await value in bundle.stream { return value }; return false })
        XCTAssertEqual(store.displayRecognizer, .parakeet)
        store.refresh()
        await fulfillment(of: [hashing], timeout: 30)
        let changed = expectation(description: "Whistle availability observed")
        withObservationTracking {
            XCTAssertFalse(store.whistleAvailable)
            XCTAssertEqual(store.displayRecognizer, .parakeet)
        } onChange: { changed.fulfill() }
        let verification = Task { await store.verifyBundledSpeech() }
        bundle.continuation.yield(true)
        await verification.value
        await fulfillment(of: [changed], timeout: 30)
        XCTAssertTrue(store.whistleAvailable)
        XCTAssertEqual(store.displayRecognizer, .parakeet, "Whistle is retired and never supersedes downloadable speech")
        XCTAssertEqual(store.installation, .checking)
        release.signal()
        await store.settleVerification()
    }

    func testVerificationPromotesOnlyNewDefaultsAndAnnouncesOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "zirmeto.d78.\(UUID())", defaults: UserDefaults
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let files = Mutex(Files()), started = expectation(description: "hash check started"), release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let store = SpeechModelsStore(root: root, defaults: defaults, storage: FakeStorage(), whistle: accepted,
            parakeetLinked: true, platform: .iOS26, physicalMemory: 6 << 30, availableMemory: { ParakeetMemory.beforeLoadBytes },
            installed: { files.withLock { $0.installed } }, verified: { files.withLock { $0.verified } },
            verify: { started.fulfill(); release.wait(); return files.withLock { $0.verified } })
        let finished = expectation(description: "verification published")
        var published = false
        store.onChange = {
            if store.installation == .verified && !published { published = true; finished.fulfill() }
        }
        store.refresh()
        await fulfillment(of: [started], timeout: 30)
        XCTAssertEqual(store.installation, .checking)
        XCTAssertEqual(store.selectedRecognizer(), .parakeet, "Capable Parakeet device without Cohere requests Parakeet")
        XCTAssertFalse(store.shows(.settings), "No download suggestion while files are being checked")
        files.withLock { $0.verified = true }
        XCTAssertEqual(store.selectedRecognizer(), .parakeet, "Published verifier result applies without relaunch/main-actor lag")
        release.signal()
        await fulfillment(of: [finished], timeout: 30)
        XCTAssertTrue(store.promotionVisible)
        store.markPromotionShown(); store.dismissPromotion()
        let reopened = SpeechModelsStore(root: root, defaults: defaults, storage: FakeStorage(), whistle: accepted,
            parakeetLinked: true, platform: .iOS26, physicalMemory: 6 << 30, availableMemory: { ParakeetMemory.beforeLoadBytes },
            installed: { true }, verified: { true }, verify: { true })
        reopened.refresh()
        await reopened.settleVerification()
        XCTAssertFalse(reopened.promotionVisible)
        reopened.choose(.whistle)
        XCTAssertEqual(reopened.selectedRecognizer(), .parakeet, "Whistle is retired; verified Parakeet remains active")
    }

    func testA12NeverSuggestsOrOpensAParakeetDownload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "zirmeto.d78.\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let checks = Mutex(0)
        let store = SpeechModelsStore(root: root, defaults: defaults, storage: FakeStorage(), whistle: accepted,
            parakeetLinked: true, platform: .iOS26, physicalMemory: 3 << 30, availableMemory: { ParakeetMemory.beforeLoadBytes },
            installed: { true }, verified: { false }, verify: { checks.withLock { $0 += 1 }; return true })
        let graph = TestGraph(root: root, suite: suite, speechModels: store, modelRoot: root)
        defer { graph.tearDown() }
        store.refresh()
        store.completed(Job(noteID: UUID(), seq: 1, kind: .transcribe, enqueuedAt: Date(), recognizer: "whistle"), outcome: .done)
        XCTAssertEqual(store.selectedRecognizer(), .appleSpeech)
        XCTAssertFalse(store.shows(.settings)); XCTAssertFalse(store.shows(.afterWhistle))
        XCTAssertNil(graph.graph.processing.parakeetDownload)
        XCTAssertEqual(checks.withLock { $0 }, 0)
    }

    func testSpeechUpgradePlanDoesNotSmuggleInTheSpeakerModels() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "zirmeto.d78.\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let store = SpeechModelsStore(root: root, defaults: defaults, storage: FakeStorage(), whistle: accepted,
            parakeetLinked: true, platform: .iOS26, physicalMemory: 6 << 30, availableMemory: { ParakeetMemory.beforeLoadBytes },
            installed: { false }, verified: { false }, verify: { false })
        let whistle = FakeTranscriber(.returns([], total: 1), recognizer: .whistle)
        let parakeet = FakeTranscriber(.returns([], total: 1), status: .notDownloaded, recognizer: .parakeet)
        let test = TestGraph(root: root, suite: suite, transcriber: whistle, speechModels: store,
                             downloadTranscriber: parakeet, modelRoot: root)
        defer { test.tearDown() }
        let ports = try XCTUnwrap(test.graph.processing.parakeetDownload)
        let plan = await ports.plan(for: nil)
        XCTAssertEqual(plan.missing, [.speech])
        XCTAssertEqual(plan.totalDownloadBytes, store.policy.downloadPlan.totalBytes)
        XCTAssertEqual(plan.requiredFreeBytes, store.policy.downloadPlan.requiredFreeBytes)
        XCTAssertTrue(store.shows(.settings))
        XCTAssertFalse(store.shows(.afterWhistle))
        store.completed(Job(noteID: UUID(), seq: 1, kind: .transcribe, enqueuedAt: Date(), recognizer: "whistle"), outcome: .done)
        XCTAssertTrue(store.shows(.afterWhistle))
        store.dismissSuggestion()
        XCTAssertFalse(store.shows(.settings)); XCTAssertFalse(store.shows(.afterWhistle))
    }

    private func seedModelDirectory(_ model: ModelDescriptor, in root: URL) throws -> URL {
        let dir = model.directory(in: root)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("notice".utf8).write(to: dir.appendingPathComponent(ModelDescriptor.noticeFile))
        return dir
    }

    func testD117TwoStepParakeetRemovalFallsBackToWhistleWhenSupported() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let suite = "zirmeto.d117.whistle.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let parakeetDir = try seedModelDirectory(ModelCatalog.parakeet, in: root)
        let store = SpeechModelsStore(root: root, defaults: defaults, storage: FakeStorage(), whistle: accepted,
            parakeetLinked: true, platform: .iOS26, physicalMemory: 6 << 30, availableMemory: { ParakeetMemory.beforeLoadBytes },
            installed: { FileManager.default.fileExists(atPath: parakeetDir.path) },
            verified: { FileManager.default.fileExists(atPath: parakeetDir.path) },
            verify: { FileManager.default.fileExists(atPath: parakeetDir.path) })
        let parakeet = FakeTranscriber(.returns([], total: 1), status: .ready, recognizer: .parakeet)
        let test = TestGraph(root: root, suite: suite, transcriber: parakeet, speechModels: store, modelRoot: root)
        defer { test.tearDown() }
        test.graph.settings.recordConsent()
        let settingsModel = SettingsModel(ports: test.graph.settingsPorts)
        await settingsModel.appeared()
        XCTAssertEqual(store.displayRecognizer, .parakeet)
        XCTAssertTrue(settingsModel.canRemove(.speech))

        // Step 1: opens confirmation 6 without deleting model files on disk.
        settingsModel.requestRemoveModel(.speech)
        XCTAssertEqual(settingsModel.pendingRemoval, ModelRemovalPrompt(part: .speech, installedBytes: ModelCatalog.parakeet.artifactBytes))
        XCTAssertTrue(FileManager.default.fileExists(atPath: parakeetDir.path))
        XCTAssertEqual(store.displayRecognizer, .parakeet)

        // Cancel keeps files intact.
        settingsModel.cancelRemoveModel()
        XCTAssertNil(settingsModel.pendingRemoval)
        XCTAssertTrue(FileManager.default.fileExists(atPath: parakeetDir.path))

        // Step 2: confirm deletes files; Whistle is retired and never selected.
        settingsModel.requestRemoveModel(.speech)
        await settingsModel.confirmRemoveModel()
        XCTAssertFalse(FileManager.default.fileExists(atPath: parakeetDir.path))
        XCTAssertEqual(store.installation, .missing)
        XCTAssertNotEqual(store.displayRecognizer, .whistle)
        XCTAssertNotEqual(store.selectedRecognizer(), .whistle)
        XCTAssertEqual(SettingsPhase2Copy.parakeetRemovedFallback, "Parakeet Ultra was removed. New meetings use Whistle.")
        XCTAssertNil(test.graph.settings.modelsConsentAt)
    }

    func testD117ParakeetRemovalWithWhistleUnavailableNeverSelectsWhistleOrShowsFallback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let suite = "zirmeto.d117.no-whistle.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let parakeetDir = try seedModelDirectory(ModelCatalog.parakeet, in: root)
        let noWhistle = WhistleCapability(arm64: true, operatingSystemSupported: true, bundleVerified: true,
                                          pipelineAccepted: false, deviceAccepted: false)
        let store = SpeechModelsStore(root: root, defaults: defaults, storage: FakeStorage(), whistle: noWhistle,
            parakeetLinked: true, platform: .iOS18, physicalMemory: 6 << 30, availableMemory: { ParakeetMemory.beforeLoadBytes },
            installed: { FileManager.default.fileExists(atPath: parakeetDir.path) },
            verified: { FileManager.default.fileExists(atPath: parakeetDir.path) },
            verify: { FileManager.default.fileExists(atPath: parakeetDir.path) })
        let parakeet = FakeTranscriber(.returns([], total: 1), status: .ready, recognizer: .parakeet)
        let test = TestGraph(root: root, suite: suite, transcriber: parakeet, speechModels: store, modelRoot: root, platform: .iOS18)
        defer { test.tearDown() }
        test.graph.settings.recordConsent()
        let settingsModel = SettingsModel(ports: test.graph.settingsPorts)
        await settingsModel.appeared()
        XCTAssertFalse(store.whistleAvailable)
        XCTAssertEqual(store.displayRecognizer, .parakeet)
        XCTAssertTrue(settingsModel.canRemove(.speech))

        settingsModel.requestRemoveModel(.speech)
        XCTAssertTrue(FileManager.default.fileExists(atPath: parakeetDir.path))
        await settingsModel.confirmRemoveModel()

        XCTAssertFalse(FileManager.default.fileExists(atPath: parakeetDir.path))
        XCTAssertEqual(store.installation, .missing)
        XCTAssertNotEqual(store.displayRecognizer, .whistle)
        XCTAssertNotEqual(store.selectedRecognizer(), .whistle)
        XCTAssertEqual(store.displayRecognizer, .parakeet, "A10/no-Whistle device lands on model-download-required state")
        XCTAssertFalse(settingsModel.speechRemovedFallbackVisible)
        XCTAssertNil(test.graph.settings.modelsConsentAt)
    }

    func testD117TwoStepSpeakerModelsRemovalDeletesBothDirectories() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let suite = "zirmeto.d117.speakers.\(UUID())"
        let diarizerDir = try seedModelDirectory(ModelCatalog.diarization, in: root)
        let voiceprintDir = try seedModelDirectory(ModelCatalog.voiceprint, in: root)
        let test = TestGraph(root: root, suite: suite, analyzer: FakeAnalyzer(), modelRoot: root)
        defer { test.tearDown() }
        test.graph.settings.recordSpeakerConsent()
        let settingsModel = SettingsModel(ports: test.graph.settingsPorts)
        await settingsModel.appeared()
        XCTAssertTrue(settingsModel.canRemove(.speakers))
        XCTAssertFalse(settingsModel.canRemove(.voices))

        // Step 1 + Cancel keep both directories intact.
        settingsModel.requestRemoveModel(.speakers)
        XCTAssertEqual(settingsModel.pendingRemoval, ModelRemovalPrompt(
            part: .speakers,
            installedBytes: ModelCatalog.diarization.artifactBytes + ModelCatalog.voiceprint.artifactBytes))
        XCTAssertTrue(FileManager.default.fileExists(atPath: diarizerDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: voiceprintDir.path))
        settingsModel.cancelRemoveModel()
        XCTAssertTrue(FileManager.default.fileExists(atPath: diarizerDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: voiceprintDir.path))

        // Step 2: confirm deletes both speaker model directories and clears speaker consent.
        settingsModel.requestRemoveModel(.speakers)
        await settingsModel.confirmRemoveModel()
        XCTAssertFalse(FileManager.default.fileExists(atPath: diarizerDir.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: voiceprintDir.path))
        XCTAssertNil(test.graph.settings.speakerModelsConsentAt)
        XCTAssertFalse(settingsModel.speechRemovedFallbackVisible)
    }

    func testD117ModelRemovalHoldsExclusionAgainstNewJobsAndInstallsWhileSuspended() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let suite = "zirmeto.d117.exclusion.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let parakeetDir = try seedModelDirectory(ModelCatalog.parakeet, in: root)
        let store = SpeechModelsStore(root: root, defaults: defaults, storage: FakeStorage(), whistle: accepted,
            parakeetLinked: true, platform: .iOS26, physicalMemory: 6 << 30, availableMemory: { ParakeetMemory.beforeLoadBytes },
            installed: { FileManager.default.fileExists(atPath: parakeetDir.path) },
            verified: { FileManager.default.fileExists(atPath: parakeetDir.path) },
            verify: { FileManager.default.fileExists(atPath: parakeetDir.path) })
        let parakeet = FakeTranscriber(.returns([], total: 1), status: .ready, recognizer: .parakeet)
        let test = TestGraph(root: root, suite: suite, transcriber: parakeet, speechModels: store, modelRoot: root)
        defer { test.tearDown() }

        let noteStore = try XCTUnwrap(test.graph.library.noteStore)
        var note = Note(id: UUID(), title: "Meeting", audioFilename: "audio.wav")
        note.duration = 2
        try await noteStore.save(note)
        try Data("audio".utf8).write(to: noteStore.audioURL(for: note))
        await test.graph.start()
        test.graph.settings.recordConsent()

        let deletionEntered = expectation(description: "model removal entered off-main deletion")
        let releaseGate = AsyncStream<Void>.makeStream()
        let gatedAdapter = SettingsAdapter(
            settings: test.graph.settings, library: test.graph.library, voices: test.graph.voices,
            processing: test.graph.processing, notices: test.graph.noticeCenter,
            transcriber: test.graph.environment.transcriber, platform: test.graph.environment.platform,
            modelsRoot: root,
            removePart: { part, modelsRoot, verifier in
                deletionEntered.fulfill()
                for await _ in releaseGate.stream { break }
                if part == .speech { try await ModelRepository.removeParakeet(in: modelsRoot, verifier: verifier) } else { try await ModelRepository.removePart(part, in: modelsRoot, verifier: verifier) }
            },
            defaults: defaults)
        let settingsModel = SettingsModel(ports: gatedAdapter)
        await settingsModel.appeared()

        settingsModel.requestRemoveModel(.speech)
        let captured = try XCTUnwrap(settingsModel.pendingRemoval)
        settingsModel.cancelRemoveModel()
        let removalTask = Task { await settingsModel.confirmRemoveModel(captured) }
        await fulfillment(of: [deletionEntered], timeout: 10)

        // While deletion is suspended, neither a new transcription job nor a standalone model install may start.
        let transcribeStarted = expectation(description: "transcribe task entered")
        let transcribeFinished = Mutex(false)
        let transcribeTask = Task {
            transcribeStarted.fulfill()
            let outcome = await test.graph.processing.transcribe(note.id)
            transcribeFinished.withLock { $0 = true }
            return outcome
        }
        await fulfillment(of: [transcribeStarted], timeout: 10)
        for _ in 0..<5 { await Task.yield() }
        test.graph.processing.models.install([.speech])
        XCTAssertFalse(test.graph.processing.models.isInstalling, "standalone install must be blocked during removal")
        XCTAssertFalse(transcribeFinished.withLock { $0 }, "transcribe must wait while removal holds queue lock")
        XCTAssertNil(test.graph.processing.state.running, "queue must not claim or start a job while deletion is in flight")
        XCTAssertTrue(test.graph.processing.models.isRemoving)

        // Release deletion; files are removed, consent is cleared, and the waiting transcribe unblocks afterward.
        releaseGate.continuation.yield(())
        releaseGate.continuation.finish()
        await removalTask.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: parakeetDir.path))
        XCTAssertNil(test.graph.settings.modelsConsentAt)
        XCTAssertNotEqual(store.displayRecognizer, .whistle)

        _ = await transcribeTask.value
        await test.graph.processing.coordinator?.awaitIdle()
    }

    func testRemovingParakeetViaSettingsAdapterPreservesCohereAndSileroVAD() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let suite = "zirmeto.d1665.parakeet-rm.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let parakeetDir = try seedModelDirectory(ModelCatalog.parakeet, in: root)
        let cohereDir = try seedModelDirectory(ModelCatalog.cohereNano, in: root)
        let vadDir = try seedModelDirectory(ModelCatalog.vad, in: root)
        let store = SpeechModelsStore(root: root, defaults: defaults, storage: FakeStorage(),
            whistle: WhistleCapability(arm64: true, operatingSystemSupported: false, bundleVerified: false, pipelineAccepted: false, deviceAccepted: false),
            parakeetLinked: true, platform: .iOS26, physicalMemory: 6 << 30, availableMemory: { ParakeetMemory.beforeLoadBytes },
            installed: { FileManager.default.fileExists(atPath: parakeetDir.path) },
            verified: { FileManager.default.fileExists(atPath: parakeetDir.path) },
            verify: { FileManager.default.fileExists(atPath: parakeetDir.path) },
            cohereLinked: true,
            cohereInstalled: { FileManager.default.fileExists(atPath: cohereDir.path) },
            cohereVerified: { FileManager.default.fileExists(atPath: cohereDir.path) },
            verifyCohere: { FileManager.default.fileExists(atPath: cohereDir.path) })
        let parakeet = FakeTranscriber(.returns([], total: 1), status: .ready, recognizer: .parakeet)
        let test = TestGraph(root: root, suite: suite, transcriber: parakeet, speechModels: store, modelRoot: root)
        defer { test.tearDown() }
        let settingsModel = SettingsModel(ports: test.graph.settingsPorts)
        await settingsModel.appeared()
        XCTAssertTrue(settingsModel.canRemove(.speech))

        settingsModel.requestRemoveModel(.speech)
        await settingsModel.confirmRemoveModel()

        XCTAssertFalse(FileManager.default.fileExists(atPath: parakeetDir.path), "Parakeet files must be deleted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: cohereDir.path), "Cohere must survive Parakeet removal")
        XCTAssertTrue(FileManager.default.fileExists(atPath: vadDir.path), "Shared Silero VAD must survive Parakeet removal")
        XCTAssertEqual(store.installation, .missing)
        XCTAssertEqual(store.cohereInstallation, .verified)
        XCTAssertEqual(store.displayRecognizer, .cohereNano)
    }

    func testRemovingCohereClearsConsentSoNextJobNeedsConsent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let suite = "zirmeto.d1665.cohere-consent.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let cohereDir = try seedModelDirectory(ModelCatalog.cohereNano, in: root)
        let store = SpeechModelsStore(root: root, defaults: defaults, storage: FakeStorage(),
            whistle: WhistleCapability(arm64: true, operatingSystemSupported: false, bundleVerified: false, pipelineAccepted: false, deviceAccepted: false),
            parakeetLinked: true, platform: .iOS26, physicalMemory: 6 << 30, availableMemory: { ParakeetMemory.beforeLoadBytes },
            installed: { false }, verified: { false }, verify: { false },
            cohereLinked: true,
            cohereInstalled: { FileManager.default.fileExists(atPath: cohereDir.path) },
            cohereVerified: { FileManager.default.fileExists(atPath: cohereDir.path) },
            verifyCohere: { FileManager.default.fileExists(atPath: cohereDir.path) })
        let cohere = FakeTranscriber(.returns([], total: 1), status: .notDownloaded, recognizer: .cohereNano)
        let test = TestGraph(root: root, suite: suite, transcriber: cohere, speechModels: store, modelRoot: root)
        defer { test.tearDown() }
        test.graph.settings.recordConsent()
        await store.settleVerification()
        store.refreshCohere()
        await store.settleVerification()
        XCTAssertTrue(test.graph.settingsPorts.canRemoveCohereNano)

        _ = try await test.graph.settingsPorts.removeCohereNano()

        XCTAssertFalse(FileManager.default.fileExists(atPath: cohereDir.path))
        XCTAssertNil(test.graph.settings.modelsConsentAt, "Removing Cohere with no other speech model must clear consent")
        let consent = ModelConsent.recorded(
            settings: test.graph.settings, speech: cohere, speakers: test.graph.environment.analyzer,
            parakeetReady: { false }, cohereReady: { false }
        )
        let allowed = await consent.allows(.transcribe, "en-US")
        XCTAssertFalse(allowed, "Next transcription must prompt for consent instead of silently re-downloading")
    }

    func testParakeetOnlyInstallCanBeRemovedWhenCohereIsAbsent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let suite = "zirmeto.d1665.parakeet-only.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let parakeetDir = try seedModelDirectory(ModelCatalog.parakeet, in: root)
        let store = SpeechModelsStore(root: root, defaults: defaults, storage: FakeStorage(),
            whistle: WhistleCapability(arm64: true, operatingSystemSupported: false, bundleVerified: false, pipelineAccepted: false, deviceAccepted: false),
            parakeetLinked: true, platform: .iOS26, physicalMemory: 6 << 30, availableMemory: { ParakeetMemory.beforeLoadBytes },
            installed: { FileManager.default.fileExists(atPath: parakeetDir.path) },
            verified: { FileManager.default.fileExists(atPath: parakeetDir.path) },
            verify: { FileManager.default.fileExists(atPath: parakeetDir.path) },
            cohereLinked: true, cohereInstalled: { false }, cohereVerified: { false }, verifyCohere: { false })
        // Default speech transcriber is Cohere (notDownloaded) while Parakeet is installed & verified.
        let cohere = FakeTranscriber(.returns([], total: 1), status: .notDownloaded, recognizer: .cohereNano)
        let test = TestGraph(root: root, suite: suite, transcriber: cohere, speechModels: store, modelRoot: root)
        defer { test.tearDown() }
        let settingsModel = SettingsModel(ports: test.graph.settingsPorts)
        await settingsModel.appeared()

        XCTAssertEqual(store.cohereInstallation, .missing)
        XCTAssertEqual(store.installation, .verified)
        XCTAssertTrue(settingsModel.canRemove(.speech), "Parakeet-only install must remain removable when Cohere is absent")

        settingsModel.requestRemoveModel(.speech)
        XCTAssertEqual(settingsModel.pendingRemoval, ModelRemovalPrompt(part: .speech, installedBytes: ModelCatalog.parakeet.artifactBytes))
        await settingsModel.confirmRemoveModel()
        XCTAssertFalse(FileManager.default.fileExists(atPath: parakeetDir.path))
        XCTAssertEqual(store.installation, .missing)
    }
}
