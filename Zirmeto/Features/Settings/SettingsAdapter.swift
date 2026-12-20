import Foundation
import Observation
import ZirmetoEngine
import ZirmetoInference
import ZirmetoNotebook

/// `SettingsPorts` over the app's stores. Its properties read observable stores, so the Settings screen follows them.
@MainActor @Observable final class SettingsAdapter: SettingsPorts {
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored private let settings: SettingsStore
    @ObservationIgnored private let library: LibraryStore
    @ObservationIgnored private let voicesStore: VoicesStore
    @ObservationIgnored private let processing: ProcessingStore
    @ObservationIgnored private let notices: NoticeCenter
    @ObservationIgnored private let transcriber: any Transcribing
    @ObservationIgnored let platform: PlatformFacts
    @ObservationIgnored private let modelsRoot: URL
    @ObservationIgnored private let verifier: ModelVerifier
    @ObservationIgnored private let removePart: (@Sendable (ModelPart, URL, ModelVerifier) async throws -> Void)?

    init(settings: SettingsStore, library: LibraryStore, voices: VoicesStore, processing: ProcessingStore,
         notices: NoticeCenter, transcriber: any Transcribing, platform: PlatformFacts,
         modelsRoot: URL = ModelCatalog.defaultRoot, verifier: ModelVerifier = .shared,
         removePart: (@Sendable (ModelPart, URL, ModelVerifier) async throws -> Void)? = nil,
         defaults: UserDefaults = .standard) {
        self.settings = settings; self.library = library; self.voicesStore = voices; self.processing = processing
        self.notices = notices; self.transcriber = transcriber; self.platform = platform
        self.modelsRoot = modelsRoot; self.verifier = verifier; self.removePart = removePart; self.defaults = defaults
    }

    /// The stored status of each part, with the standalone install and the running job's model download over it.
    var speechModels: SpeechModelsStore? { processing.speechModels }
    var semanticSearchModels: SemanticSearchModelStore? { processing.semanticSearchModels }
    var localLLMModels: LocalLLMModelStore? { processing.localLLMModels }
    var summaryModels: LocalLLMModelStore? { processing.summaryModels }
    var modelStatuses: [ModelPart: ModelPartStatus] {
        var statuses = processing.models.statuses
        if let speechModels, speechModels.parakeetCapable {
            if speechModels.installation == .checking { statuses[.speech] = .checking }
            if speechModels.installation == .unavailable { statuses[.speech] = .failed(.fileCheckFailed) }
            if speechModels.installation == .missing, statuses[.speech] == .ready { statuses[.speech] = .notDownloaded }
        }
        return statuses
    }

    func consented(to part: ModelPart) -> Bool {
        part == .speech ? settings.downloadsAllowed : settings.speakerDownloadsAllowed
    }

    func size(of part: ModelPart) -> ModelSize { ModelRows.size(of: part, recognizer: recognizer, platform: platform) }

    func refreshModels() async {
        speechModels?.refresh()
        semanticSearchModels?.refresh()
        localLLMModels?.refresh()
        summaryModels?.refresh()
        await speechModels?.settleVerification()
        await semanticSearchModels?.settleVerification()
        await localLLMModels?.settleVerification()
        await summaryModels?.settleVerification()
        // Model rows must read the newly verified files before Settings publishes its loaded marker.
        await processing.models.refresh()
    }

    func speechLanguages() async -> [SpeechLanguage] { await transcriber.speechLanguages() }

    var recognizer: SpeechRecognizer {
        if let speechModels {
            if speechModels.displayRecognizer == .parakeet { return .parakeet }
            if speechModels.cohereCapable { return .cohereNano }
            if speechModels.parakeetCapable { return .parakeet }
        }
        return transcriber.recognizer
    }

    var voices: Int { voicesStore.savedVoices.count }
    var trash: Int { library.notes.count { $0.trashedAt != nil } }
    var notes: [Note] { library.notes }

    /// The notification permission as `NoticeCenter` last read it, so Settings and the banners agree.
    var notificationsOff: Bool { notices.facts.notificationsOff }
    func refreshNotices() async { await notices.refresh() }

    var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }

    func canRemove(_ part: ModelPart) -> Bool {
        guard !processing.models.isInstalling, !processing.models.isRemoving, processing.state.running == nil else {
            return false
        }
        return isRemovablePart(part)
    }

    var canRemoveCohereNano: Bool {
        guard !processing.models.isInstalling, !processing.models.isRemoving, processing.state.running == nil else {
            return false
        }
        guard let speechModels else { return false }
        return speechModels.cohereCapable && speechModels.cohereInstallation == .verified
    }

    func removeCohereNano() async throws -> Bool {
        guard canRemoveCohereNano, let store = speechModels else { return false }
        return try await processing.withIdleModelExclusion {
            guard store.cohereCapable && store.cohereInstallation == .verified else { return false }
            let fellBackToWhistle = try await store.removeCohereNano(verifier: verifier)
            if store.installation != .verified {
                settings.modelsConsentAt = nil
            }
            await processing.models.refresh()
            return fellBackToWhistle
        } ?? false
    }

    private func isRemovablePart(_ part: ModelPart) -> Bool {
        switch part {
        case .speech:
            if let speechModels {
                return speechModels.parakeetCapable && speechModels.installation == .verified
            }
            return recognizer == .parakeet && modelStatuses[.speech] == .ready
        case .speakers:
            return modelStatuses[.speakers] == .ready
        case .voices:
            return false
        }
    }

    func removeModel(_ part: ModelPart) async throws -> Bool {
        guard canRemove(part) else { return false }
        let removePart = self.removePart
        return try await processing.withIdleModelExclusion {
            guard isRemovablePart(part) else { return false }
            switch part {
            case .speech:
                let fellBackToWhistle: Bool
                if let speechModels {
                    if let removePart {
                        fellBackToWhistle = try await speechModels.removeParakeet(verifier: verifier) { root, verifier in
                            try await removePart(.speech, root, verifier)
                        }
                    } else {
                        fellBackToWhistle = try await speechModels.removeParakeet(verifier: verifier)
                    }
                } else if let removePart {
                    try await removePart(.speech, modelsRoot, verifier)
                    fellBackToWhistle = false
                } else {
                    try await ModelRepository.removeParakeet(in: modelsRoot, verifier: verifier)
                    fellBackToWhistle = false
                }
                settings.modelsConsentAt = nil
                await processing.models.refresh()
                return fellBackToWhistle
            case .speakers:
                if let removePart { try await removePart(.speakers, modelsRoot, verifier) } else { try await ModelRepository.removePart(.speakers, in: modelsRoot, verifier: verifier) }
                settings.speakerModelsConsentAt = nil
                await processing.models.refresh()
                return false
            case .voices:
                return false
            }
        } ?? false
    }
}
