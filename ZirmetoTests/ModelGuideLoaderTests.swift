import XCTest
import ZirmetoEngine
import ZirmetoEngineTesting
import ZirmetoNotebook
import ZirmetoWhistle
@testable import Zirmeto

@MainActor final class ModelGuideLoaderTests: XCTestCase {
    private var defaultRemaining: ModelGuideFactsLoader.RemainingSnapshot {
        ModelGuideFactsLoader.RemainingSnapshot(
            parakeet: ModelCatalog.parakeetBytes,
            cohere: ModelCatalog.cohereNanoBytes,
            speakers: ModelCatalog.speakerBytes,
            voices: ModelCatalog.voiceprintBytes,
            semanticSearch: ModelCatalog.semanticSearchBytes,
            titleRefinement: ModelCatalog.titleRefinementBytes
        )
    }

    // MARK: - Title refinement availability and File Details

    func testTitleRefinementShownOnSupportedDeviceAndOmittedOnUnsupportedDevice() async throws {
        let modelRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: modelRoot) }

        let titleStore = LocalLLMModelStore(
            model: ModelCatalog.titleRefinement,
            root: modelRoot,
            installed: { true },
            verified: { true },
            verify: { true }
        )
        titleStore.refresh()
        await titleStore.settleVerification()
        XCTAssertTrue(titleStore.isInstalled)

        let test = TestGraph(localLLMModels: titleStore, modelRoot: modelRoot)
        defer { test.tearDown() }

        let supportedFacts = ModelGuideFactsLoader.build(
            ports: test.graph.settingsPorts,
            settings: test.graph.settings,
            processing: test.graph.processing,
            library: test.graph.library,
            remaining: defaultRemaining,
            llamaRuntimeAvailable: true,
            availableMemoryBytes: TitleRefinementPolicy.titleOnlyMinimumAvailableMemoryBytes
        )
        XCTAssertTrue(supportedFacts.optionalTitleRefinementOffered)
        XCTAssertEqual(supportedFacts.titleRefinementState, .downloaded)
        let supportedGuide = ModelGuidePlan.build(facts: supportedFacts)
        XCTAssertTrue(supportedGuide.sections.first { $0.id == .titles }?.showsTitleRefinement == true)
        XCTAssertTrue(supportedGuide.sections.first { $0.id == .ready }?.entries.contains { $0.subject == .titleRefinement } == true)
        let supportedDetails = ModelFileDetailsPlan.build(facts: supportedFacts)
        XCTAssertTrue(supportedDetails.entries.contains { $0.subject == .titleRefinement })

        let lowMemoryFacts = ModelGuideFactsLoader.build(
            ports: test.graph.settingsPorts,
            settings: test.graph.settings,
            processing: test.graph.processing,
            library: test.graph.library,
            remaining: defaultRemaining,
            llamaRuntimeAvailable: true,
            availableMemoryBytes: TitleRefinementPolicy.titleOnlyMinimumAvailableMemoryBytes - 1
        )
        XCTAssertFalse(lowMemoryFacts.optionalTitleRefinementOffered)
        XCTAssertFalse(ModelGuidePlan.build(facts: lowMemoryFacts).sections.first { $0.id == .titles }?.showsTitleRefinement ?? true)
        XCTAssertFalse(ModelFileDetailsPlan.build(facts: lowMemoryFacts).entries.contains { $0.subject == .titleRefinement })

        let noRuntimeFacts = ModelGuideFactsLoader.build(
            ports: test.graph.settingsPorts,
            settings: test.graph.settings,
            processing: test.graph.processing,
            library: test.graph.library,
            remaining: defaultRemaining,
            llamaRuntimeAvailable: false,
            availableMemoryBytes: TitleRefinementPolicy.titleOnlyMinimumAvailableMemoryBytes
        )
        XCTAssertFalse(noRuntimeFacts.optionalTitleRefinementOffered)
        XCTAssertFalse(ModelFileDetailsPlan.build(facts: noRuntimeFacts).entries.contains { $0.subject == .titleRefinement })
    }

    // MARK: - Speech download attribution independent of selected recognizer

    func testDownloadingParakeetWhileNanoIsSelectedKeepsNanoInUseAndReady() async throws {
        let modelRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: modelRoot) }
        let suite = "zirmeto.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let capability = WhistleCapability(
            arm64: true, operatingSystemSupported: false, bundleVerified: false,
            pipelineAccepted: false, deviceAccepted: false
        )
        let speechModels = SpeechModelsStore(
            root: modelRoot, defaults: defaults, storage: FakeStorage(),
            whistle: capability, parakeetLinked: true, platform: .iOS26, physicalMemory: 6 << 30,
            availableMemory: { ParakeetMemory.beforeLoadBytes },
            installed: { false }, verified: { false }, verify: { false },
            cohereLinked: true, cohereInstalled: { true }, cohereVerified: { true }, verifyCohere: { true }
        )
        speechModels.refresh()
        await speechModels.settleVerification()
        XCTAssertEqual(speechModels.displayRecognizer, .cohereNano)

        let hold = FakeModelInstallRecorder(holdDownload: true)
        let cohere = FakeTranscriber(.returns([], total: 1), status: .ready, recognizer: .cohereNano)
        let parakeet = FakeTranscriber(.returns([], total: 1), status: .notDownloaded, recognizer: .parakeet, installRecorder: hold)
        let test = TestGraph(suite: suite, transcriber: cohere, speechModels: speechModels, modelRoot: modelRoot)
        defer { test.tearDown() }

        // Attribute progress via the pinned installer callback independently of selection.
        speechModels.installerChanged(.installing(
            parts: [.speech],
            progress: DownloadProgress(part: .speech, doneBytes: 42, totalBytes: 100, verifying: false),
            waiters: 1,
            speech: ModelCatalog.parakeet
        ))
        let viaPinned = ModelGuideFactsLoader.build(
            ports: test.graph.settingsPorts,
            settings: test.graph.settings,
            processing: test.graph.processing,
            library: test.graph.library,
            remaining: defaultRemaining
        )
        XCTAssertEqual(viaPinned.cohereState, .inUse)
        XCTAssertEqual(viaPinned.parakeetState, .downloading(percent: 42))
        let readySubjects = ModelGuidePlan.build(facts: viaPinned).sections.first { $0.id == .ready }?.entries.map(\.subject) ?? []
        XCTAssertTrue(readySubjects.contains(.cohereNano))
        XCTAssertFalse(readySubjects.contains(.parakeet))

        // Attribute progress via ModelInstalls standalone download independently of selection.
        speechModels.installerChanged(.idle)
        await speechModels.settleVerification()
        test.graph.processing.models.install([.speech], speechTranscriber: parakeet)
        defer { test.graph.processing.models.cancel() }
        XCTAssertEqual(test.graph.processing.models.activeSpeechDownloadRecognizer, .parakeet)
        let viaInstalls = ModelGuideFactsLoader.build(
            ports: test.graph.settingsPorts,
            settings: test.graph.settings,
            processing: test.graph.processing,
            library: test.graph.library,
            remaining: defaultRemaining
        )
        XCTAssertEqual(viaInstalls.cohereState, .inUse)
        if case .downloading = viaInstalls.parakeetState { } else {
            XCTFail("Expected Parakeet to show downloading while Nano remains selected, got \(viaInstalls.parakeetState)")
        }
    }

    func testDownloadingNanoWhileParakeetIsSelectedKeepsParakeetInUseAndReady() async throws {
        let modelRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: modelRoot) }
        let suite = "zirmeto.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let capability = WhistleCapability(
            arm64: true, operatingSystemSupported: false, bundleVerified: false,
            pipelineAccepted: false, deviceAccepted: false
        )
        let speechModels = SpeechModelsStore(
            root: modelRoot, defaults: defaults, storage: FakeStorage(),
            whistle: capability, parakeetLinked: true, platform: .iOS26, physicalMemory: 6 << 30,
            availableMemory: { ParakeetMemory.beforeLoadBytes },
            installed: { true }, verified: { true }, verify: { true },
            cohereLinked: true, cohereInstalled: { false }, cohereVerified: { false }, verifyCohere: { false }
        )
        speechModels.refresh()
        await speechModels.settleVerification()
        speechModels.choose(.parakeet)
        XCTAssertEqual(speechModels.displayRecognizer, .parakeet)

        let hold = FakeModelInstallRecorder(holdDownload: true)
        let parakeet = FakeTranscriber(.returns([], total: 1), status: .ready, recognizer: .parakeet)
        let cohere = FakeTranscriber(.returns([], total: 1), status: .notDownloaded, recognizer: .cohereNano, installRecorder: hold)
        let test = TestGraph(suite: suite, transcriber: parakeet, speechModels: speechModels, modelRoot: modelRoot)
        defer { test.tearDown() }

        speechModels.installerChanged(.installing(
            parts: [.speech],
            progress: DownloadProgress(part: .speech, doneBytes: 35, totalBytes: 100, verifying: false),
            waiters: 1,
            speech: ModelCatalog.cohereNano
        ))
        let viaPinned = ModelGuideFactsLoader.build(
            ports: test.graph.settingsPorts,
            settings: test.graph.settings,
            processing: test.graph.processing,
            library: test.graph.library,
            remaining: defaultRemaining
        )
        XCTAssertEqual(viaPinned.parakeetState, .inUse)
        XCTAssertEqual(viaPinned.cohereState, .downloading(percent: 35))
        let readySubjects = ModelGuidePlan.build(facts: viaPinned).sections.first { $0.id == .ready }?.entries.map(\.subject) ?? []
        XCTAssertTrue(readySubjects.contains(.parakeet))
        XCTAssertFalse(readySubjects.contains(.cohereNano))

        speechModels.installerChanged(.idle)
        await speechModels.settleVerification()
        test.graph.processing.models.install([.speech], speechTranscriber: cohere)
        defer { test.graph.processing.models.cancel() }
        XCTAssertEqual(test.graph.processing.models.activeSpeechDownloadRecognizer, .cohereNano)
        let viaInstalls = ModelGuideFactsLoader.build(
            ports: test.graph.settingsPorts,
            settings: test.graph.settings,
            processing: test.graph.processing,
            library: test.graph.library,
            remaining: defaultRemaining
        )
        XCTAssertEqual(viaInstalls.parakeetState, .inUse)
        if case .downloading = viaInstalls.cohereState { } else {
            XCTFail("Expected Nano to show downloading while Parakeet remains selected, got \(viaInstalls.cohereState)")
        }
    }

    // MARK: - Speaker bundle per-file installation and remaining bytes

    func testSpeakerBundleFreshAndPartiallyInstalledStates() async throws {
        let modelRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: modelRoot) }

        let test = TestGraph(analyzer: FakeAnalyzer(modelIdentity: nil), modelRoot: modelRoot)
        defer { test.tearDown() }
        await test.graph.processing.models.refresh()
        test.graph.settings.identifySpeakers = true

        // Fresh install: neither diarizer nor CAM++ installed -> diarizer shows grouped 93 MB cost, voices shows prerequisite.
        let freshSnapshot = await ModelGuideFactsLoader.readRemaining(in: modelRoot)
        XCTAssertFalse(freshSnapshot.diarizerInstalled)
        XCTAssertFalse(freshSnapshot.voiceprintInstalled)
        let freshFacts = ModelGuideFactsLoader.build(
            ports: test.graph.settingsPorts,
            settings: test.graph.settings,
            processing: test.graph.processing,
            library: test.graph.library,
            remaining: freshSnapshot
        )
        XCTAssertEqual(
            freshFacts.speakersState,
            .notDownloaded(remainingBytes: ModelCatalog.speakerBytes + ModelCatalog.voiceprintBytes)
        )
        XCTAssertEqual(freshFacts.voicesState, .needsTellApart)

        // Partial install: diarizer finished on disk, CAM++ interrupted with a reusable .part prefix.
        let diarizerDir = ModelCatalog.diarization.directory(in: modelRoot)
        try FileManager.default.createDirectory(at: diarizerDir, withIntermediateDirectories: true)
        try Data("notice".utf8).write(to: diarizerDir.appendingPathComponent(ModelDescriptor.noticeFile))
        for artifact in ModelCatalog.diarization.artifacts {
            let fileURL = diarizerDir.appendingPathComponent(artifact.name)
            FileManager.default.createFile(atPath: fileURL.path, contents: nil)
            let handle = try FileHandle(forWritingTo: fileURL)
            try handle.truncate(atOffset: UInt64(artifact.size))
            try handle.close()
        }
        let voiceDownload = try XCTUnwrap(ModelCatalog.voiceprintModel.download)
        let voiceStage = ModelCatalog.voiceprint.staging(in: modelRoot)
        try FileManager.default.createDirectory(at: voiceStage, withIntermediateDirectories: true)
        let voicePart = voiceStage.appendingPathComponent("\(voiceDownload.sha256).part")
        let partialBytes: Int64 = 5_000_000
        FileManager.default.createFile(atPath: voicePart.path, contents: nil)
        let voiceHandle = try FileHandle(forWritingTo: voicePart)
        try voiceHandle.truncate(atOffset: UInt64(partialBytes))
        try voiceHandle.close()

        let partialSnapshot = await ModelGuideFactsLoader.readRemaining(in: modelRoot)
        XCTAssertTrue(partialSnapshot.diarizerInstalled)
        XCTAssertFalse(partialSnapshot.voiceprintInstalled)
        XCTAssertEqual(partialSnapshot.speakers, 0)
        XCTAssertEqual(partialSnapshot.voices, ModelCatalog.voiceprintBytes - partialBytes)

        let partialFacts = ModelGuideFactsLoader.build(
            ports: test.graph.settingsPorts,
            settings: test.graph.settings,
            processing: test.graph.processing,
            library: test.graph.library,
            remaining: partialSnapshot
        )
        XCTAssertEqual(partialFacts.speakersState, .downloaded)
        XCTAssertEqual(partialFacts.voicesState, .notDownloaded(remainingBytes: ModelCatalog.voiceprintBytes - partialBytes))
    }
}
