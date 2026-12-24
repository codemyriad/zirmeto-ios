import Foundation
import Testing
import ZirmetoEngine
import ZirmetoNotebook

/// The model download screen over fake ports.
@MainActor @Suite struct ModelDownloadModelTests {
    private static let note = UUID()
    private static let fresh = ModelDownloadPlan(missing: [.speech, .speakers], speakersInstallBytes: 54_000_000)

    @MainActor private final class FakePorts: ModelDownloadPorts {
        var plan = ModelDownloadModelTests.fresh
        var usable = Int64.max
        var askNotifications = false
        var notificationsAsked = false
        var consents: [[ModelPart]] = []
        var declines = 0
        var declinedParts: [ModelPart] = []
        var transcribed: [UUID] = []
        var downloads: [[ModelPart]] = []
        var language: String? = "it-IT"

        var beforePlan: (() async -> Void)?
        var beforeStorage: (() async -> Void)?
        var beforeNotifications: (() async -> Void)?
        var requested: [(UUID?, ModelPart?)] = []
        func plan(for noteID: UUID?, part: ModelPart?) async -> ModelDownloadPlan {
            requested.append((noteID, part))
            await beforePlan?()
            return plan
        }
        func speechLanguage() -> String? { language }
        func usableBytes() async -> Int64 { await beforeStorage?(); return usable }
        func recordConsent(for parts: [ModelPart]) { consents.append(parts) }
        func recordDeclined() { declines += 1 }
        func recordDeclined(part: ModelPart) { declinedParts.append(part) }
        func transcribe(_ noteID: UUID) async -> TranscribeOutcome { transcribed.append(noteID); return .queued(changed: true) }
        func downloadModels(_ parts: [ModelPart]) { downloads.append(parts) }
        func askNotificationsOnce() async { await beforeNotifications?(); if askNotifications { notificationsAsked = true } }
    }

    private let ports = FakePorts()

    private func model(noteID: UUID? = note, effects: Effects) async -> ModelDownloadModel {
        let model = ModelDownloadModel(noteID: noteID, ports: ports)
        model.onEffect = { effects.list.append($0) }
        await model.load()
        return model
    }

    @MainActor private final class Effects { var list: [ModelDownloadModel.Effect] = [] }

    @Test func closingDuringAStalePlanDoesNotQueueOrPresentLateContent() async {
        let entered = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
        ports.plan = ModelDownloadPlan(missing: [], requiredFreeBytes: 0)
        ports.beforePlan = {
            entered.continuation.yield(())
            var iterator = release.stream.makeAsyncIterator()
            _ = await iterator.next()
        }
        let effects = Effects()
        let model = ModelDownloadModel(noteID: Self.note, ports: ports)
        model.onEffect = { effects.list.append($0) }
        let loading = Task { await model.load() }
        var iterator = entered.stream.makeAsyncIterator()
        _ = await iterator.next()
        model.close()
        release.continuation.yield(())
        await loading.value
        #expect(ports.transcribed.isEmpty && ports.consents.isEmpty)
        #expect(model.plan == nil && effects.list == [.close])
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["plan", "storage", "notifications"])
    func disappearanceDuringDownloadPreparationPreventsLateConsentAndQueue(_ phase: String) async {
        let entered = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
        let hold: () async -> Void = {
            entered.continuation.yield(())
            var iterator = release.stream.makeAsyncIterator()
            _ = await iterator.next()
        }
        switch phase {
        case "plan": ports.beforePlan = hold
        case "storage": ports.beforeStorage = hold
        default: ports.beforeNotifications = hold
        }
        let model = ModelDownloadModel(noteID: Self.note, ports: ports)
        let downloading = Task { await model.download() }
        var iterator = entered.stream.makeAsyncIterator()
        _ = await iterator.next()
        model.disappeared()
        release.continuation.yield(())
        await downloading.value
        #expect(ports.consents.isEmpty && ports.transcribed.isEmpty && ports.downloads.isEmpty)
    }

    @Test func presentationSplitsOnlyMissingSpeakerModelsWithoutChangingInstallConsent() {
        let catalog = ModelPlan([.init(.voices, [ModelCatalog.voiceprint])])
        let plan = ModelDownloadPlan.plan(speech: .ready, speakers: .notDownloaded, forNote: true,
            identifySpeakers: true, speakersInstallBytes: 100, recognizer: .parakeet, catalog: catalog)
        #expect(plan.missing == [.speakers])
        #expect(plan.displayParts == [.voices])
        #expect(plan.displayBytes[.voices] == ModelCatalog.voiceprint.downloadBytes)
        #expect(plan.totalDownloadBytes == ModelCatalog.voiceprint.downloadBytes)
        let apple = ModelDownloadPlan.plan(speech: .notDownloaded, speakers: .ready, forNote: true,
            identifySpeakers: true, speakersInstallBytes: 100, catalog: catalog)
        #expect(apple.displayParts == [.speech] && apple.displayBytes[.speech] == nil)
        #expect(apple.totalDownloadBytes == nil)
    }

    // ports: ModelDownloadViewModelTest#showsTheMissingPartsWithTheirSizesAndTheSpaceTheInstallNeeds
    @Test func showsTheMissingPartsAndTheSpaceTheInstallNeeds() async {
        let effects = Effects()
        let model = await model(effects: effects)
        #expect(model.plan?.missing == [.speech, .speakers])
        #expect(model.plan?.requiredFreeBytes == ModelDownloadPlan.speechInstallBytes + 54_000_000)
        #expect(model.withNote)
        #expect(model.noSpaceBytes == nil)
        #expect(await self.model(noteID: nil, effects: effects).withNote == false)
        #expect(effects.list.isEmpty)
    }

    /// D59 (2): on a device that keeps Apple Speech the screen names the speech language a transcription will hear,
    /// set in Settings; a Parakeet device hears it and a speakers-only job recognises no speech, so neither names one.
    @Test func theSpeechLanguageIsNamedOnlyWhereAppleSpeechWillHearIt() async {
        let effects = Effects()
        #expect(await model(effects: effects).speechLanguage == "it-IT", "a note's transcription")
        #expect(await model(noteID: nil, effects: effects).speechLanguage == "it-IT", "the download from Settings")
        ports.plan = ModelDownloadPlan(missing: [.speakers], speakersInstallBytes: 54_000_000)
        #expect(await model(effects: effects).speechLanguage == "it-IT", "Apple's assets are in, the job still transcribes")
        ports.plan = ModelDownloadPlan(missing: [.speakers], speakersInstallBytes: 54_000_000, speakersOnly: true)
        #expect(await model(effects: effects).speechLanguage == nil, "Identify speakers recognises no speech")
        ports.plan = Self.fresh
        ports.language = nil
        #expect(await model(effects: effects).speechLanguage == nil, "Parakeet hears the language")
        #expect(effects.list.isEmpty)
    }

    // ports: ModelDownloadViewModelTest#aStaleEntryQueuesItsNoteAndPopsItself
    @Test func aStaleEntryQueuesItsNoteAndClosesItself() async {
        ports.plan = ModelDownloadPlan(missing: [], requiredFreeBytes: 0)
        let effects = Effects()
        let model = await model(effects: effects)
        #expect(model.plan == nil)
        #expect(ports.transcribed == [Self.note])
        #expect(effects.list == [.close])
        #expect(ports.consents.isEmpty)
    }

    // ports: ModelDownloadViewModelTest#aStaleEntryWithoutANoteOnlyPops
    @Test func aStaleEntryWithoutANoteOnlyCloses() async {
        ports.plan = ModelDownloadPlan(missing: [], requiredFreeBytes: 0)
        let effects = Effects()
        _ = await model(noteID: nil, effects: effects)
        #expect(ports.transcribed.isEmpty)
        #expect(effects.list == [.close])
    }

    // ports: ModelDownloadViewModelTest#downloadAndTranscribeRecordsConsentQueuesTheNoteAndGoesBack
    @Test func downloadAndTranscribeRecordsConsentQueuesTheNoteAndGoesBack() async {
        let effects = Effects()
        let model = await model(effects: effects)
        await model.download()
        #expect(ports.consents == [[.speech, .speakers]])
        #expect(ports.transcribed == [Self.note])
        #expect(ports.downloads.isEmpty)
        #expect(effects.list == [.close])
        await model.download()
        #expect(ports.consents.count == 1, "a closing screen starts nothing again")
    }

    // ports: ModelDownloadViewModelTest#downloadWithoutANoteStartsTheStandaloneDownloadOfTheMissingParts
    @Test func downloadWithoutANoteStartsTheStandaloneDownloadOfTheMissingParts() async {
        ports.plan = ModelDownloadPlan(missing: [.speakers], speakersInstallBytes: 54_000_000)
        let effects = Effects()
        let model = await model(noteID: nil, effects: effects)
        await model.download()
        #expect(ports.consents == [[.speakers]])
        #expect(ports.downloads == [[.speakers]])
        #expect(ports.transcribed.isEmpty)
        #expect(effects.list == [.close])
    }

    @Test(arguments: ModelPart.allCases)
    func eachSettingsRowKeepsItsPartWhenThePlanIsReadAgain(_ part: ModelPart) async {
        let expected: [ModelPart] = part == .speech ? [.speech] : [.speakers]
        ports.plan = ModelDownloadPlan(missing: expected, speakersInstallBytes: 54_000_000)
        let model = ModelDownloadModel(noteID: nil, ports: ports, part: part)
        await model.load()
        await model.download()
        #expect(ports.requested.count == 2)
        #expect(ports.requested.allSatisfy { $0.0 == nil && $0.1 == part })
        #expect(ports.consents == [expected])
        #expect(ports.downloads == [expected])
        #expect(ports.transcribed.isEmpty)
        if part != .speech { #expect(model.speechLanguage == nil) }
    }

    @Test(arguments: ModelPart.allCases)
    func aRequestedStandalonePartExcludesOtherMissingParts(_ part: ModelPart) {
        let plan = ModelDownloadPlan.plan(speech: .notDownloaded, speakers: .notDownloaded, forNote: false,
            identifySpeakers: true, speakersInstallBytes: 54_000_000, requestedPart: part)
        let expected: [ModelPart] = part == .speech ? [.speech] : [.speakers]
        #expect(plan.missing == expected)
        #expect(plan.requiredFreeBytes == (part == .speech ? ModelDownloadPlan.speechInstallBytes : 54_000_000))
    }

    @Test func aStandaloneSelectionCannotReplaceTheNotesPinnedPlan() async {
        let model = ModelDownloadModel(noteID: Self.note, ports: ports, part: .speech)
        await model.load()
        #expect(ports.requested.first?.0 == Self.note)
        #expect(ports.requested.first?.1 == nil)
        let plan = ModelDownloadPlan.plan(speech: .notDownloaded, speakers: .notDownloaded, forNote: true,
            identifySpeakers: true, speakersInstallBytes: 54_000_000, requestedPart: .speech)
        #expect(plan.missing == [.speech, .speakers])
    }

    // ports: ModelDownloadViewModelTest#notEnoughSpaceShowsTheBannerAndRecordsNoConsentUntilRetryFits
    @Test func notEnoughSpaceShowsTheBannerAndRecordsNoConsentUntilRetryFits() async {
        ports.usable = Self.fresh.requiredFreeBytes - 1
        let effects = Effects()
        let model = await model(effects: effects)
        await model.download()
        #expect(model.noSpaceBytes == Self.fresh.requiredFreeBytes)
        #expect(!model.busy)
        #expect(ports.consents.isEmpty)
        #expect(effects.list.isEmpty)

        ports.usable = Self.fresh.requiredFreeBytes
        await model.download()
        #expect(model.noSpaceBytes == nil)
        #expect(ports.consents.count == 1)
        #expect(ports.transcribed == [Self.note])
        #expect(effects.list == [.close])
    }

    // ports: ModelDownloadViewModelTest#asksForNotificationsOnceBeforeTheFirstDownload
    @Test func asksForNotificationsOnceBeforeTheFirstDownload() async {
        ports.askNotifications = true
        let effects = Effects()
        await model(effects: effects).download()
        #expect(ports.notificationsAsked)
        #expect(ports.consents.count == 1)
        #expect(ports.transcribed == [Self.note])
        #expect(effects.list == [.close])

        // A second download (another note) asks nothing again.
        ports.askNotifications = true
        let second = Effects()
        await model(effects: second).download()
        #expect(ports.consents.count == 2)
        #expect(second.list == [.close])
    }

    // ports: ModelDownloadViewModelTest#notNowRecordsTheRefusalAndGoesBackWithoutConsent
    @Test func notNowRecordsTheRefusalAndGoesBackWithoutConsent() async {
        let effects = Effects()
        let model = await model(effects: effects)
        model.notNow()
        model.notNow()
        #expect(ports.declines == 1)
        #expect(ports.consents.isEmpty)
        #expect(ports.transcribed.isEmpty)
        #expect(effects.list == [.close])
    }

    /// Identify speakers without consent: declining the speaker models is no refusal of the speech model, which
    /// automatic transcription reads.
    @Test func notNowForASpeakersOnlyJobRefusesNoSpeechModel() async {
        ports.plan = ModelDownloadPlan.plan(speech: .notDownloaded, speakers: .notDownloaded, forNote: true,
                                            identifySpeakers: false, speakersOnly: true, speakersInstallBytes: 54_000_000)
        let effects = Effects()
        let model = await model(effects: effects)
        #expect(model.identifiesSpeakers)
        model.notNow()
        #expect(ports.declines == 0)
        #expect(ports.consents.isEmpty)
        #expect(effects.list == [.close])
        // A transcription's plan still says "Download and transcribe".
        ports.plan = Self.fresh
        #expect(await self.model(effects: Effects()).identifiesSpeakers == false)
    }

    @Test func notNowForAStandaloneSpeakerPartRecordsTheDeclinedPartOnlyWhenOpenedFromASwitch() async {
        ports.plan = ModelDownloadPlan.plan(speech: .notDownloaded, speakers: .notDownloaded, forNote: false,
                                            identifySpeakers: true, speakersInstallBytes: 54_000_000,
                                            requestedPart: .speakers)
        for part in [ModelPart.speakers, .voices] {
            let effects = Effects()
            let model = ModelDownloadModel(noteID: nil, ports: ports, part: part)
            model.onEffect = { effects.list.append($0) }
            await model.load()
            model.notNow()
            #expect(effects.list == [.close])
        }
        #expect(ports.declinedParts.isEmpty, "opening from a Settings row or Saved voices must not flip the switch off")

        for part in [ModelPart.speakers, .voices] {
            let effects = Effects()
            let model = ModelDownloadModel(noteID: nil, ports: ports, part: part, declineTurnsOff: true)
            model.onEffect = { effects.list.append($0) }
            await model.load()
            model.notNow()
            #expect(effects.list == [.close])
        }
        #expect(ports.declinedParts == [.speakers, .voices])
    }

    // ports: ModelDownloadViewModelTest#closeOnlyPopsAndSourcesOpenLicenses
    @Test func closeOnlyClosesAndSourcesOpenLicenses() async {
        let effects = Effects()
        let model = await model(effects: effects)
        model.openSources()
        model.close()
        #expect(effects.list == [.openLicenses, .close])
        #expect(ports.declines == 0)
        #expect(ports.consents.isEmpty)
    }

    @Test func theStandaloneDownloadPlansTheSpeakerModelsEvenWithIdentifySpeakersOff() {
        func plan(speech: ModelPartStatus, speakers: ModelPartStatus, forNote: Bool, identify: Bool) -> [ModelPart] {
            ModelDownloadPlan.plan(speech: speech, speakers: speakers, forNote: forNote, identifySpeakers: identify,
                                   speakersInstallBytes: 54_000_000).missing
        }
        // The Speakers row of Settings, tapped with Identify speakers off.
        #expect(plan(speech: .ready, speakers: .notDownloaded, forNote: false, identify: false) == [.speakers])
        #expect(plan(speech: .notDownloaded, speakers: .failed(.interrupted), forNote: false, identify: false)
                == [.speech, .speakers])
        // A note's job needs the speaker models only when it tells speakers apart.
        #expect(plan(speech: .ready, speakers: .notDownloaded, forNote: true, identify: false).isEmpty)
        #expect(plan(speech: .ready, speakers: .notDownloaded, forNote: true, identify: true) == [.speakers])
        #expect(plan(speech: .unsupported, speakers: .ready, forNote: false, identify: true).isEmpty,
                "a language the device cannot transcribe has nothing to download")
    }

    @Test func aSpeakersOnlyJobPlansTheSpeakerModelsAlone() {
        func plan(speech: ModelPartStatus, speakers: ModelPartStatus, identify: Bool) -> [ModelPart] {
            ModelDownloadPlan.plan(speech: speech, speakers: speakers, forNote: true, identifySpeakers: identify,
                                   speakersOnly: true, speakersInstallBytes: 54_000_000).missing
        }
        // Identify speakers asks for the speaker models whatever the switch says, and never for the speech model.
        #expect(plan(speech: .notDownloaded, speakers: .notDownloaded, identify: false) == [.speakers])
        #expect(plan(speech: .notDownloaded, speakers: .ready, identify: true).isEmpty)
    }

    // ports: ModelDownloadViewModelTest#showsTheMissingPartsWithTheirSizesAndTheSpaceTheInstallNeeds (the figures)
    /// The speech row advertises Ultra alone. A fresh transfer and the install space both include
    /// the shared speech detector, which has no row of its own.
    @Test func aParakeetDeviceShowsEachPartsDownloadAndTheSpaceOfTheWholeInstall() {
        let fresh = ModelPlan.of(ready: { _ in false }, speech: ModelCatalog.parakeet)
        let plan = ModelDownloadPlan.plan(speech: .notDownloaded, speakers: .notDownloaded, forNote: false,
                                          identifySpeakers: true, speakersInstallBytes: 1, recognizer: .parakeet,
                                          catalog: fresh)
        #expect(plan.missing == [.speech, .speakers])
        let speech: Int64 = 465_446_146, speakers: Int64 = 64_915_668 + 27_138_478
        #expect(plan.downloadBytes == [.speech: speech, .speakers: speakers])
        #expect(plan.totalDownloadBytes == fresh.totalBytes - ModelCatalog.vad.downloadBytes)
        #expect(plan.remainingDownloadBytes == fresh.totalBytes)
        #expect(plan.totalTransferSize == .megabytes(558))
        #expect(plan.remainingTransferSize == .megabytes(560))
        #expect(plan.requiredFreeBytes == fresh.requiredFreeBytes, "the speech detector counts in the free space")
        #expect(SizeText(bytes: plan.downloadBytes[.speech]!).english() == "444 MB", "D4 and D16")
        #expect(SizeText(bytes: plan.downloadBytes[.speakers]!).english() == "88 MB")
        #expect(SizeText(bytes: plan.totalDownloadBytes!).english() == "532 MB")
        #expect(SizeText(bytes: fresh.totalBytes).english() == "533 MB")
        #expect(SizeText(bytes: plan.requiredFreeBytes).english() == "1.2 GB")
    }

    /// Only what is still missing counts: a speech detector already installed is neither shown nor asked room for,
    /// and an installed diarizer leaves CAM++ alone on the speakers row.
    @Test func aParakeetPlanCountsOnlyTheModelsStillMissing() {
        let catalog = ModelPlan.of(ready: { $0 == ModelCatalog.vad || $0 == ModelCatalog.diarization }, speech: ModelCatalog.parakeet)
        let plan = ModelDownloadPlan.plan(speech: .notDownloaded, speakers: .notDownloaded, forNote: false,
                                          identifySpeakers: true, speakersInstallBytes: 1, recognizer: .parakeet,
                                          catalog: catalog)
        #expect(plan.downloadBytes == [.speech: ModelCatalog.parakeetBytes, .speakers: ModelCatalog.voiceprintBytes])
        #expect(plan.requiredFreeBytes == catalog.requiredFreeBytes)
        // A speakers-only job on a Parakeet device: the speaker models' own figures.
        let speakers = ModelDownloadPlan.plan(speech: .notDownloaded, speakers: .notDownloaded, forNote: true,
                                              identifySpeakers: false, speakersOnly: true, speakersInstallBytes: 54_000_000,
                                              recognizer: .parakeet, catalog: ModelPlan.of { _ in false })
        #expect(speakers.missing == [.speakers])
        #expect(speakers.totalDownloadBytes == ModelCatalog.speakerBytes + ModelCatalog.voiceprintBytes)
        #expect(speakers.requiredFreeBytes == 54_000_000, "what the speaker models' installer checks")
    }

    /// On a device that keeps Apple Speech the speech part has no size (iOS does not tell it first), so the body
    /// quotes no total and the space check keeps its estimate.
    @Test func anAppleSpeechDeviceShowsNoSpeechSizeAndKeepsItsEstimate() {
        let plan = ModelDownloadPlan.plan(speech: .notDownloaded, speakers: .notDownloaded, forNote: false,
                                          identifySpeakers: true, speakersInstallBytes: 54_000_000,
                                          recognizer: .appleSpeech, catalog: ModelPlan.of { _ in false })
        #expect(plan.downloadBytes == [.speakers: ModelCatalog.speakerBytes + ModelCatalog.voiceprintBytes])
        #expect(plan.totalDownloadBytes == nil)
        #expect(plan.requiredFreeBytes == ModelDownloadPlan.speechInstallBytes + 54_000_000)
        #expect(ModelDownloadPlan.fullDownloadBytes(.voices) == ModelDownloadPlan.fullDownloadBytes(.speakers))
    }

    @Test func thePlanKeepsThePartOrderAndNeedsNoSpaceWhenComplete() {
        #expect(ModelDownloadPlan(missing: [.speakers, .speech], speakersInstallBytes: 1).missing == [.speech, .speakers])
        #expect(ModelDownloadPlan(missing: [], speakersInstallBytes: 1).requiredFreeBytes == 0)
        #expect(ModelDownloadPlan(missing: [.speakers], speakersInstallBytes: 54_000_000).requiredFreeBytes == 54_000_000,
                "the screen asks for what the installer checks")
    }

    @Test func defaultThreeModelSetupComputesDynamicRemainingTotalAndRoundsUpOnce() {
        // Fresh install: Cohere + Nemotron diarization + CAM++ = 389,507,830 B -> 390 MB rounded up.
        let fresh = ModelPlan.of { _ in false }
        let allMissing = ModelDownloadPlan.plan(
            speech: .notDownloaded, speakers: .notDownloaded, forNote: false,
            identifySpeakers: true, speakersInstallBytes: 1, recognizer: .cohereNano, catalog: fresh
        )
        #expect(allMissing.missing == [.speech, .speakers])
        #expect(allMissing.displayParts == [.speech, .speakers, .voices])
        #expect(allMissing.totalDownloadBytes == Int64(297_453_684 + 64_915_668 + 27_138_478))
        #expect(allMissing.totalDownloadBytes == 389_507_830)
        #expect(allMissing.totalTransferSize == .megabytes(390))

        // Partial install (only CAM++ recognition missing): 27,138,478 B -> 28 MB rounded up.
        let onlyVoicesCatalog = ModelPlan.of { $0 == ModelCatalog.cohereNano || $0 == ModelCatalog.vad || $0 == ModelCatalog.diarization }
        let onlyVoices = ModelDownloadPlan.plan(
            speech: .ready, speakers: .notDownloaded, forNote: false,
            identifySpeakers: true, speakersInstallBytes: 1, recognizer: .cohereNano, catalog: onlyVoicesCatalog
        )
        #expect(onlyVoices.displayParts == [.voices])
        #expect(onlyVoices.totalDownloadBytes == 27_138_478)
        #expect(onlyVoices.totalTransferSize == .megabytes(28))

        // All verified/ready: no prompt, zero bytes.
        let ready = ModelDownloadPlan.plan(
            speech: .ready, speakers: .ready, forNote: false,
            identifySpeakers: true, speakersInstallBytes: 1, recognizer: .cohereNano,
            catalog: ModelPlan.of { _ in true }
        )
        #expect(ready.isEmpty)
        #expect(ready.totalDownloadBytes == nil)
        #expect(ready.remainingDownloadBytes == nil)
    }

    @Test func openGuideEmitsEffectWithoutMutatingConsentOrClosing() async {
        let effects = Effects()
        let model = await model(effects: effects)
        model.openGuide()
        #expect(effects.list == [.openGuide])
        #expect(ports.consents.isEmpty && ports.transcribed.isEmpty && ports.downloads.isEmpty && ports.declines == 0)
        #expect(model.plan != nil)
    }

    @Test func remainingDownloadBytesReflectsPartialStagingAndNilForAppleSpeech() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let stage = ModelCatalog.diarization.staging(in: root)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        let download = try #require(ModelCatalog.diarizationModel.download)
        try Data(repeating: 0x01, count: 1024).write(to: stage.appendingPathComponent("\(download.sha256).part"))

        let plan = ModelDownloadPlan.plan(
            speech: .ready,
            speakers: .notDownloaded,
            forNote: true,
            identifySpeakers: true,
            speakersInstallBytes: 54_000_000,
            recognizer: .cohereNano,
            catalog: ModelPlan.of(root: root),
            root: root
        )
        #expect(plan.remainingDownloadBytes == ModelCatalog.speakerBytes + ModelCatalog.voiceprintBytes - 1024)

        let apple = ModelDownloadPlan.plan(
            speech: .notDownloaded,
            speakers: .notDownloaded,
            forNote: true,
            identifySpeakers: true,
            speakersInstallBytes: 54_000_000,
            recognizer: .appleSpeech,
            catalog: ModelPlan.of(root: root),
            root: root
        )
        #expect(apple.remainingDownloadBytes == nil)
        #expect(apple.remainingTransferSize == nil)
    }

    @Test func remainingSpeechTransferCountsMissingDetectorOnceAndReusesItsPrefix() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let stage = ModelCatalog.vad.staging(in: root)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        let download = try #require(ModelCatalog.sileroVad.download)
        try Data(repeating: 1, count: 1024).write(to: stage.appendingPathComponent("\(download.sha256).part"))
        func offer(_ recognizer: SpeechRecognizer, _ catalog: ModelPlan) -> ModelDownloadPlan {
            .plan(speech: .notDownloaded, speakers: .ready, forNote: true, identifySpeakers: false,
                  speakersInstallBytes: 0, recognizer: recognizer, catalog: catalog, root: root)
        }

        let freshCohere = ModelPlan.of(root: root, speech: ModelCatalog.cohereNano)
        let cohereSpeech = try #require(freshCohere.missing.first { $0.part == .speech })
        let coherePlan = offer(.cohereNano, freshCohere)
        #expect(coherePlan.displayBytes[.speech] == ModelCatalog.cohereNanoBytes)
        #expect(coherePlan.remainingDownloadBytes == ModelCatalog.cohereNanoBytes + ModelCatalog.vad.downloadBytes - 1024)
        #expect(coherePlan.requiredFreeBytes == ModelPlan([cohereSpeech]).requiredFreeBytes)

        let freshParakeet = ModelPlan.of(root: root, speech: ModelCatalog.parakeet)
        let parakeetSpeech = try #require(freshParakeet.missing.first { $0.part == .speech })
        let parakeetPlan = offer(.parakeet, freshParakeet)
        #expect(parakeetPlan.displayBytes[.speech] == ModelCatalog.parakeetBytes)
        #expect(parakeetPlan.remainingDownloadBytes == ModelCatalog.parakeetBytes + ModelCatalog.vad.downloadBytes - 1024)
        #expect(parakeetPlan.requiredFreeBytes == ModelPlan([parakeetSpeech]).requiredFreeBytes)

        let guide = ModelGuideFacts.speechTransfers(in: root)
        #expect(guide.cohere == coherePlan.remainingDownloadBytes)
        #expect(guide.parakeet == parakeetPlan.remainingDownloadBytes)

        let installedDetectorCohere = ModelPlan.of(ready: { $0 == ModelCatalog.vad }, speech: ModelCatalog.cohereNano)
        #expect(offer(.cohereNano, installedDetectorCohere).remainingDownloadBytes == ModelCatalog.cohereNanoBytes)
        let installedDetectorParakeet = ModelPlan.of(ready: { $0 == ModelCatalog.vad }, speech: ModelCatalog.parakeet)
        #expect(offer(.parakeet, installedDetectorParakeet).remainingDownloadBytes == ModelCatalog.parakeetBytes)
    }
}
