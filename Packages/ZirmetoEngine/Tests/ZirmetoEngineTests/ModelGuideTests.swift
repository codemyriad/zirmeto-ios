import Foundation
import Testing
@testable import ZirmetoEngine
import ZirmetoNotebook

struct ModelGuideTests {
    @Test func fullDeviceStartsWithNanoAndShowsRecordFirstReadyAndAllApplicableSections() {
        let facts = ModelGuideFacts(
            parakeetCapable: true,
            parakeetState: .notDownloaded(remainingBytes: ModelCatalog.parakeetBytes),
            cohereCapable: true,
            cohereState: .notDownloaded(remainingBytes: ModelCatalog.cohereNanoBytes),
            speakersSupported: true,
            speakersState: .notDownloaded(remainingBytes: ModelCatalog.speakerBytes),
            savedVoicesSupported: true,
            voicesState: .needsTellApart,
            semanticSearchOffered: true,
            semanticSearchState: .notDownloaded(remainingBytes: ModelCatalog.semanticSearchBytes),
            optionalTitleRefinementOffered: false,
            hasPendingRecording: true
        )

        let plan = ModelGuidePlan.build(facts: facts)
        #expect(plan.sections.map(\.id) == [.nano, .ready, .speech, .speakers, .search, .titles, .wifi])

        let nano = plan.sections[0]
        #expect(nano.showsNanoTradeoff == true)
        #expect(nano.entries.map(\.subject) == [.cohereNano])

        let ready = plan.sections[1]
        #expect(ready.showsRecordFirstLine == true)
        #expect(ready.entries.isEmpty)

        let speech = plan.sections[2]
        #expect(speech.entries.map(\.subject) == [.cohereNano, .parakeet])
        #expect(speech.entries.map(\.includesLanguages) == [true, true])
        #expect(speech.showsNoAutoRouting == true)

        let titles = plan.sections[5]
        #expect(titles.showsTitleRefinement == false)
    }

    @Test func omitsUnsupportedSpeechModelsAndPendingWifiSection() {
        let facts = ModelGuideFacts(
            parakeetCapable: false,
            cohereCapable: false,
            speakersSupported: true,
            savedVoicesSupported: false,
            semanticSearchOffered: false,
            optionalTitleRefinementOffered: false,
            hasPendingRecording: false
        )

        let plan = ModelGuidePlan.build(facts: facts)
        #expect(plan.sections.map(\.id) == [.ready, .speakers, .search, .titles])
        #expect(plan.sections[0].showsRecordFirstLine == true)
        #expect(plan.sections[0].entries.isEmpty)
        #expect(plan.sections[1].showsSavedVoicesExplanation == false)
        #expect(plan.sections[1].entries.map(\.subject) == [.tellSpeakersApart])
        #expect(plan.sections[2].showsSemanticSearchExplanation == false)
        #expect(plan.sections[2].entries.isEmpty)
    }

    @Test func cohereWithoutParakeetOmitsComparisonTradeoffAndAutoRoutingNote() {
        let facts = ModelGuideFacts(
            parakeetCapable: false,
            cohereCapable: true,
            cohereState: .inUse,
            speakersSupported: false,
            semanticSearchOffered: false,
            hasPendingRecording: false
        )

        let plan = ModelGuidePlan.build(facts: facts)
        #expect(plan.sections.map(\.id) == [.nano, .ready, .speech, .search, .titles])
        #expect(plan.sections[0].showsNanoTradeoff == false)
        #expect(plan.sections[1].showsRecordFirstLine == true)
        #expect(plan.sections[1].entries == [ModelGuideModelEntry(subject: .cohereNano, status: .inUse)])
        #expect(plan.sections[2].entries.map(\.subject) == [.cohereNano])
        #expect(plan.sections[2].showsNoAutoRouting == false)
    }

    @Test func presenceAloneNeverMarksSpeechModelReadyOrSelected() {
        let checking = ModelGuideFacts.speechState(
            installation: .checking,
            runnable: true,
            selected: true,
            downloadingPercent: nil,
            remainingBytes: 100
        )
        #expect(checking == .notDownloaded(remainingBytes: 100))
        #expect(!checking.isReadyToUse)

        let unavailable = ModelGuideFacts.speechState(
            installation: .unavailable,
            runnable: true,
            selected: true,
            downloadingPercent: nil,
            remainingBytes: 100
        )
        #expect(unavailable == .notDownloaded(remainingBytes: 100))
        #expect(!unavailable.isReadyToUse)

        let unrunnable = ModelGuideFacts.speechState(
            installation: .verified,
            runnable: false,
            selected: true,
            downloadingPercent: nil,
            remainingBytes: 100
        )
        #expect(unrunnable == .notDownloaded(remainingBytes: 100))
        #expect(!unrunnable.isReadyToUse)

        let downloading = ModelGuideFacts.speechState(
            installation: .missing,
            runnable: false,
            selected: false,
            downloadingPercent: 46,
            remainingBytes: 100
        )
        #expect(downloading == .downloading(percent: 46))
        #expect(!downloading.isReadyToUse)

        let active = ModelGuideFacts.speechState(
            installation: .verified,
            runnable: true,
            selected: true,
            downloadingPercent: nil,
            remainingBytes: 0
        )
        #expect(active == .inUse)
        #expect(active.isReadyToUse)

        let standby = ModelGuideFacts.speechState(
            installation: .verified,
            runnable: true,
            selected: false,
            downloadingPercent: nil,
            remainingBytes: 0
        )
        #expect(standby == .downloaded)
        #expect(standby.isReadyToUse)
    }

    @Test func readySectionIncludesAllVerifiedUsableModels() {
        let facts = ModelGuideFacts(
            parakeetCapable: true,
            parakeetState: .downloaded,
            cohereCapable: true,
            cohereState: .inUse,
            speakersSupported: true,
            speakersState: .downloaded,
            savedVoicesSupported: true,
            voicesState: .downloaded,
            semanticSearchOffered: true,
            semanticSearchState: .downloaded,
            optionalTitleRefinementOffered: true,
            hasPendingRecording: false
        )

        let plan = ModelGuidePlan.build(facts: facts)
        let ready = plan.sections.first { $0.id == .ready }
        #expect(ready?.showsRecordFirstLine == true)
        #expect(ready?.entries.map(\.subject) == [
            .cohereNano, .parakeet, .tellSpeakersApart, .recogniseVoices, .semanticSearch
        ])
        let titles = plan.sections.first { $0.id == .titles }
        #expect(titles?.showsTitleRefinement == true)
    }

    @Test func voiceRecognitionStatusTracksPrerequisiteState() {
        let blockedOn = ModelGuideFacts.voiceRecognitionState(
            speakersStatus: .notDownloaded,
            voicesStatus: .notDownloaded,
            identifySpeakersEnabled: true,
            remainingBytes: ModelCatalog.voiceprintBytes
        )
        #expect(blockedOn == .needsTellApart)

        let blockedOff = ModelGuideFacts.voiceRecognitionState(
            speakersStatus: .notDownloaded,
            voicesStatus: .notDownloaded,
            identifySpeakersEnabled: false,
            remainingBytes: ModelCatalog.voiceprintBytes
        )
        #expect(blockedOff == .offUntilTellApart)

        let ready = ModelGuideFacts.voiceRecognitionState(
            speakersStatus: .ready,
            voicesStatus: .ready,
            identifySpeakersEnabled: true,
            remainingBytes: 0
        )
        #expect(ready == .downloaded)
    }

    @Test func remainingDownloadBytesSubtractsReusablePartialDataOnly() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let model = ModelCatalog.cohereNano
        let fullBytes = model.downloadBytes
        #expect(model.remainingDownloadBytes(in: root) == fullBytes)

        // Write a reusable .part prefix in staging.
        let stage = model.staging(in: root)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        let download = try #require(model.artifacts.first?.download)
        let partFile = stage.appendingPathComponent("\(download.sha256).part")
        let prefixBytes = 4096
        try Data(repeating: 0xAB, count: prefixBytes).write(to: partFile)
        #expect(model.remainingDownloadBytes(in: root) == fullBytes - Int64(prefixBytes))

        // An oversized .part cannot be reused and does not reduce remaining bytes.
        let tinyDownload = Artifact("tiny.bin.zst", 10, "abcdef", "https://dist.gocassini.com/tiny.bin.zst")
        let tinyDecoded = Artifact("tiny.bin", 20, "123456", download: tinyDownload)
        let tinyModel = ModelDescriptor("tiny-test", "123456", [tinyDecoded])
        let tinyStage = tinyModel.staging(in: root)
        try FileManager.default.createDirectory(at: tinyStage, withIntermediateDirectories: true)
        try Data(repeating: 0x01, count: 15).write(to: tinyStage.appendingPathComponent("\(tinyDownload.sha256).part"))
        #expect(tinyModel.remainingDownloadBytes(in: root) == 10)

        // Already-decoded staged file needs 0 bytes.
        try Data(repeating: 0x02, count: 20).write(to: tinyStage.appendingPathComponent("tiny.bin"))
        #expect(tinyModel.remainingDownloadBytes(in: root) == 0)
    }

    @Test func fileDetailsKeepInstalledFootprintSeparateAndIncludeBothChecksums() {
        let facts = ModelGuideFacts(
            parakeetCapable: true,
            cohereCapable: true,
            speakersSupported: true,
            savedVoicesSupported: true,
            semanticSearchOffered: true
        )

        let details = ModelFileDetailsPlan.build(facts: facts)
        #expect(details.entries.map(\.subject) == [
            .cohereNano, .parakeet, .sileroVad, .tellSpeakersApart, .recogniseVoices, .semanticSearch
        ])

        let nano = try! #require(details.entries.first { $0.subject == .cohereNano })
        #expect(nano.installedBytes == ModelCatalog.cohereNano.artifactBytes)
        #expect(nano.transferBytes == ModelCatalog.cohereNano.downloadBytes)
        #expect(nano.installedBytes != nano.transferBytes)
        #expect(nano.files.count == 1)
        #expect(nano.files[0].address == ModelCatalog.cohereNanoModel.download?.url)
        #expect(nano.files[0].downloadSha256 == ModelCatalog.cohereNanoModel.download?.sha256)
        #expect(nano.files[0].decodedSha256 == ModelCatalog.cohereNanoModel.sha256)
    }

    @Test func fileDetailsListTheSharedDetectorOnNanoOnlyDevicesAndFallBackToAppleSpeech() throws {
        var facts = ModelGuideFacts(
            parakeetCapable: false,
            cohereCapable: true,
            appleSpeechAvailable: true,
            speakersSupported: false,
            savedVoicesSupported: false,
            semanticSearchOffered: false
        )
        let details = ModelFileDetailsPlan.build(facts: facts)
        #expect(details.entries.map(\.subject) == [.cohereNano, .sileroVad])
        #expect(!details.entries.contains { $0.subject == .parakeet })

        facts.cohereCapable = false
        #expect(ModelFileDetailsPlan.build(facts: facts).entries.map(\.subject) == [.appleSpeech])
    }
}
