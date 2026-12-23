import Foundation

/// A model or feature entry shown in the offline model guide (`D-1616` / `D-1617`, updated for `D129` / `D-1665`).
public enum ModelGuideSubject: String, Hashable, Sendable, CaseIterable {
    case cohereNano
    case parakeet
    case tellSpeakersApart
    case recogniseVoices
    case semanticSearch
    case titleRefinement
    case sileroVad
    case appleSpeech
}

/// Local installation and selection status for one model in the offline model guide.
public enum ModelGuideInstallState: Hashable, Sendable {
    case inUse
    case downloaded
    case downloading(percent: Int)
    case notDownloaded(remainingBytes: Int64?)
    case needsTellApart
    case offUntilTellApart

    /// True only when the model is verified and usable right away (not merely present on disk).
    public var isReadyToUse: Bool {
        switch self {
        case .inUse, .downloaded: true
        case .downloading, .notDownloaded, .needsTellApart, .offUntilTellApart: false
        }
    }

    public var remainingBytes: Int64? {
        if case .notDownloaded(let bytes) = self { return bytes }
        return nil
    }
}

/// Device, feature, and local installation facts that build the offline model guide.
/// All fields come from actual local state; never from network requests.
public struct ModelGuideFacts: Hashable, Sendable {
    public var parakeetCapable: Bool
    public var parakeetState: ModelGuideInstallState
    public var cohereCapable: Bool
    public var cohereState: ModelGuideInstallState
    public var appleSpeechAvailable: Bool
    public var speakersSupported: Bool
    public var speakersState: ModelGuideInstallState
    public var identifySpeakersEnabled: Bool
    public var savedVoicesSupported: Bool
    public var voicesState: ModelGuideInstallState
    public var recogniseSavedVoicesEnabled: Bool
    public var semanticSearchOffered: Bool
    public var semanticSearchState: ModelGuideInstallState
    public var optionalTitleRefinementOffered: Bool
    public var titleRefinementState: ModelGuideInstallState
    public var hasPendingRecording: Bool

    public init(
        parakeetCapable: Bool,
        parakeetState: ModelGuideInstallState = .notDownloaded(remainingBytes: ModelCatalog.parakeetBytes),
        cohereCapable: Bool,
        cohereState: ModelGuideInstallState = .notDownloaded(remainingBytes: ModelCatalog.cohereNanoBytes),
        appleSpeechAvailable: Bool = false,
        speakersSupported: Bool = true,
        speakersState: ModelGuideInstallState = .notDownloaded(remainingBytes: ModelCatalog.speakerBytes + ModelCatalog.voiceprintBytes),
        identifySpeakersEnabled: Bool = true,
        savedVoicesSupported: Bool = true,
        voicesState: ModelGuideInstallState = .needsTellApart,
        recogniseSavedVoicesEnabled: Bool = true,
        semanticSearchOffered: Bool = true,
        semanticSearchState: ModelGuideInstallState = .notDownloaded(remainingBytes: ModelCatalog.semanticSearchBytes),
        optionalTitleRefinementOffered: Bool = false,
        titleRefinementState: ModelGuideInstallState = .notDownloaded(remainingBytes: ModelCatalog.titleRefinementBytes),
        hasPendingRecording: Bool = false
    ) {
        self.parakeetCapable = parakeetCapable
        self.parakeetState = parakeetState
        self.cohereCapable = cohereCapable
        self.cohereState = cohereState
        self.appleSpeechAvailable = appleSpeechAvailable
        self.speakersSupported = speakersSupported
        self.speakersState = speakersState
        self.identifySpeakersEnabled = identifySpeakersEnabled
        self.savedVoicesSupported = savedVoicesSupported
        self.voicesState = voicesState
        self.recogniseSavedVoicesEnabled = recogniseSavedVoicesEnabled
        self.semanticSearchOffered = semanticSearchOffered
        self.semanticSearchState = semanticSearchState
        self.optionalTitleRefinementOffered = optionalTitleRefinementOffered
        self.titleRefinementState = titleRefinementState
        self.hasPendingRecording = hasPendingRecording
    }

    /// Each speech choice is an independent install. Both reuse the same best-effort detector.
    public static func speechTransfers(in root: URL) -> (parakeet: Int64, cohere: Int64) {
        let detector = ModelCatalog.vad.remainingDownloadBytes(in: root)
        func transfer(_ model: ModelDescriptor) -> Int64 {
            let remaining = model.remainingDownloadBytes(in: root)
            return remaining == 0 && model.ready(in: root) ? 0 : remaining + detector
        }
        return (transfer(ModelCatalog.parakeet), transfer(ModelCatalog.cohereNano))
    }

    /// Maps local speech model verification, runnability, and selection into a guide status.
    /// Presence alone never marks a model as usable or selected.
    public static func speechState(
        installation: ParakeetInstallation,
        runnable: Bool,
        selected: Bool,
        downloadingPercent: Int?,
        remainingBytes: Int64
    ) -> ModelGuideInstallState {
        if let downloadingPercent {
            return .downloading(percent: min(max(downloadingPercent, 0), 100))
        }
        if installation == .verified && runnable {
            return selected ? .inUse : .downloaded
        }
        return .notDownloaded(remainingBytes: max(0, remainingBytes))
    }

    /// Maps a `ModelPartStatus` for speaker separation into a guide status.
    public static func partState(
        status: ModelPartStatus?,
        remainingBytes: Int64
    ) -> ModelGuideInstallState {
        switch status {
        case .ready:
            return .downloaded
        case .downloading(let fraction):
            let pct = Int((min(max(fraction ?? 0, 0), 1) * 100).rounded(.down))
            return .downloading(percent: pct)
        case .checking:
            return .downloading(percent: 100)
        case .notDownloaded, .failed, .unsupported, nil:
            return .notDownloaded(remainingBytes: max(0, remainingBytes))
        }
    }

    /// Maps saved-voice recognition status, reflecting when Tell speakers apart is a prerequisite.
    public static func voiceRecognitionState(
        speakersStatus: ModelPartStatus?,
        voicesStatus: ModelPartStatus?,
        identifySpeakersEnabled: Bool,
        remainingBytes: Int64
    ) -> ModelGuideInstallState {
        if speakersStatus != .ready {
            return identifySpeakersEnabled ? .needsTellApart : .offUntilTellApart
        }
        if voicesStatus == .ready && !identifySpeakersEnabled {
            return .needsTellApart
        }
        return partState(status: voicesStatus, remainingBytes: remainingBytes)
    }

    /// Derives per-file speaker separation and saved-voice recognition states from aggregate installer status,
    /// per-file installation on disk, remaining compressed bytes, and user switches while preserving grouped consent.
    public static func speakerBundleStates(
        aggregateStatus: ModelPartStatus?,
        diarizerInstalled: Bool,
        voiceprintInstalled: Bool,
        identifySpeakersEnabled: Bool,
        diarizerRemainingBytes: Int64,
        voiceprintRemainingBytes: Int64
    ) -> (speakers: ModelGuideInstallState, voices: ModelGuideInstallState) {
        let diarizerReady = aggregateStatus == .ready || (diarizerInstalled && aggregateStatus != .unsupported)
        let voiceprintReady = aggregateStatus == .ready || (voiceprintInstalled && aggregateStatus != .unsupported)

        let speakersStatus: ModelPartStatus? = diarizerReady ? .ready : aggregateStatus
        let voicesStatus: ModelPartStatus? = voiceprintReady ? .ready : aggregateStatus

        // Grouped consent: when the diarizer is missing, installing it downloads the missing speaker bundle
        // (diarizer + CAM++ on a fresh install).
        let speakersRemaining = diarizerReady
            ? 0
            : max(0, diarizerRemainingBytes) + (voiceprintReady ? 0 : max(0, voiceprintRemainingBytes))
        let speakersState = partState(status: speakersStatus, remainingBytes: speakersRemaining)
        let voicesState = voiceRecognitionState(
            speakersStatus: speakersStatus,
            voicesStatus: voicesStatus,
            identifySpeakersEnabled: identifySpeakersEnabled,
            remainingBytes: voiceprintReady ? 0 : max(0, voiceprintRemainingBytes)
        )
        return (speakersState, voicesState)
    }
}

/// One question section of the offline model guide (`contract/MODELS.md#mobile-model-guide-d-1616`).
public enum ModelGuideSectionID: String, Hashable, Sendable, CaseIterable {
    case nano
    case ready
    case speech
    case speakers
    case search
    case titles
    case wifi
}

/// One model row inside a guide section.
public struct ModelGuideModelEntry: Hashable, Sendable, Identifiable {
    public var id: ModelGuideSubject { subject }
    public var subject: ModelGuideSubject
    public var status: ModelGuideInstallState
    public var includesLanguages: Bool
    public var includesParakeetDescription: Bool

    public init(
        subject: ModelGuideSubject,
        status: ModelGuideInstallState,
        includesLanguages: Bool = false,
        includesParakeetDescription: Bool = false
    ) {
        self.subject = subject
        self.status = status
        self.includesLanguages = includesLanguages
        self.includesParakeetDescription = includesParakeetDescription
    }
}

/// Content of one applicable guide section.
public struct ModelGuideSection: Hashable, Sendable, Identifiable {
    public var id: ModelGuideSectionID
    public var entries: [ModelGuideModelEntry]
    public var showsNanoTradeoff: Bool
    public var showsRecordFirstLine: Bool
    public var showsNoAutoRouting: Bool
    public var showsSavedVoicesExplanation: Bool
    public var showsSemanticSearchExplanation: Bool
    public var showsTitleRefinement: Bool

    public init(
        id: ModelGuideSectionID,
        entries: [ModelGuideModelEntry] = [],
        showsNanoTradeoff: Bool = false,
        showsRecordFirstLine: Bool = false,
        showsNoAutoRouting: Bool = false,
        showsSavedVoicesExplanation: Bool = false,
        showsSemanticSearchExplanation: Bool = false,
        showsTitleRefinement: Bool = false
    ) {
        self.id = id
        self.entries = entries
        self.showsNanoTradeoff = showsNanoTradeoff
        self.showsRecordFirstLine = showsRecordFirstLine
        self.showsNoAutoRouting = showsNoAutoRouting
        self.showsSavedVoicesExplanation = showsSavedVoicesExplanation
        self.showsSemanticSearchExplanation = showsSemanticSearchExplanation
        self.showsTitleRefinement = showsTitleRefinement
    }
}

/// Pure, deterministic builder for the offline model guide.
public struct ModelGuidePlan: Hashable, Sendable {
    public var sections: [ModelGuideSection]

    public init(sections: [ModelGuideSection]) {
        self.sections = sections
    }

    public static func build(facts: ModelGuideFacts) -> ModelGuidePlan {
        var sections: [ModelGuideSection] = []

        // 1. Chinese / Nano question (only when Cohere Transcribe 2 Nano is capable on this device).
        if facts.cohereCapable {
            sections.append(ModelGuideSection(
                id: .nano,
                entries: [ModelGuideModelEntry(subject: .cohereNano, status: facts.cohereState)],
                showsNanoTradeoff: facts.parakeetCapable
            ))
        }

        // 2. What can I use right away? (D129: recording, saving and playback work offline right away;
        //    no speech weights are bundled, followed by any verified usable installs).
        var readyEntries: [ModelGuideModelEntry] = []
        if facts.cohereCapable && facts.cohereState.isReadyToUse {
            readyEntries.append(ModelGuideModelEntry(subject: .cohereNano, status: facts.cohereState))
        }
        if facts.parakeetCapable && facts.parakeetState.isReadyToUse {
            readyEntries.append(ModelGuideModelEntry(subject: .parakeet, status: facts.parakeetState))
        }
        if facts.speakersSupported && facts.identifySpeakersEnabled && facts.speakersState.isReadyToUse {
            readyEntries.append(ModelGuideModelEntry(subject: .tellSpeakersApart, status: facts.speakersState))
        }
        if facts.speakersSupported
            && facts.savedVoicesSupported
            && facts.identifySpeakersEnabled
            && facts.recogniseSavedVoicesEnabled
            && facts.speakersState.isReadyToUse
            && facts.voicesState.isReadyToUse {
            readyEntries.append(ModelGuideModelEntry(subject: .recogniseVoices, status: facts.voicesState))
        }
        if facts.semanticSearchOffered && facts.semanticSearchState.isReadyToUse {
            readyEntries.append(ModelGuideModelEntry(subject: .semanticSearch, status: facts.semanticSearchState))
        }
        if facts.optionalTitleRefinementOffered && facts.titleRefinementState.isReadyToUse {
            readyEntries.append(ModelGuideModelEntry(subject: .titleRefinement, status: facts.titleRefinementState))
        }
        sections.append(ModelGuideSection(
            id: .ready,
            entries: readyEntries,
            showsRecordFirstLine: true
        ))

        // 3. Which model speaks my language? (only models supported on this device; Whistle retired by D129/D-1665).
        var speechEntries: [ModelGuideModelEntry] = []
        if facts.cohereCapable {
            speechEntries.append(ModelGuideModelEntry(
                subject: .cohereNano,
                status: facts.cohereState,
                includesLanguages: true
            ))
        }
        if facts.parakeetCapable {
            speechEntries.append(ModelGuideModelEntry(
                subject: .parakeet,
                status: facts.parakeetState,
                includesLanguages: true,
                includesParakeetDescription: true
            ))
        }
        if !speechEntries.isEmpty {
            sections.append(ModelGuideSection(
                id: .speech,
                entries: speechEntries,
                showsNoAutoRouting: facts.cohereCapable && facts.parakeetCapable
            ))
        }

        // 4. Who said what?
        if facts.speakersSupported {
            var speakerEntries: [ModelGuideModelEntry] = [
                ModelGuideModelEntry(subject: .tellSpeakersApart, status: facts.speakersState)
            ]
            if facts.savedVoicesSupported {
                speakerEntries.append(ModelGuideModelEntry(subject: .recogniseVoices, status: facts.voicesState))
            }
            sections.append(ModelGuideSection(
                id: .speakers,
                entries: speakerEntries,
                showsSavedVoicesExplanation: facts.savedVoicesSupported
            ))
        }

        // 5. What if I forget the exact words?
        var searchEntries: [ModelGuideModelEntry] = []
        if facts.semanticSearchOffered {
            searchEntries.append(ModelGuideModelEntry(subject: .semanticSearch, status: facts.semanticSearchState))
        }
        sections.append(ModelGuideSection(
            id: .search,
            entries: searchEntries,
            showsSemanticSearchExplanation: facts.semanticSearchOffered
        ))

        // 6. Do titles need a download?
        var titleEntries: [ModelGuideModelEntry] = []
        if facts.optionalTitleRefinementOffered {
            titleEntries.append(ModelGuideModelEntry(subject: .titleRefinement, status: facts.titleRefinementState))
        }
        sections.append(ModelGuideSection(
            id: .titles,
            entries: titleEntries,
            showsTitleRefinement: facts.optionalTitleRefinementOffered
        ))

        // 7. Can I wait for Wi-Fi? (only when a recording is pending).
        if facts.hasPendingRecording {
            sections.append(ModelGuideSection(id: .wifi))
        }

        return ModelGuidePlan(sections: sections)
    }
}

/// One file artifact shown on the technical file details page.
public struct ModelFileDetailArtifact: Hashable, Sendable, Identifiable {
    public var id: String { "\(name)-\(decodedSha256)" }
    public var name: String
    public var address: String?
    public var downloadSha256: String?
    public var decodedSha256: String
    public var downloadBytes: Int64?
    public var installedBytes: Int64

    public init(
        name: String,
        address: String?,
        downloadSha256: String?,
        decodedSha256: String,
        downloadBytes: Int64?,
        installedBytes: Int64
    ) {
        self.name = name
        self.address = address
        self.downloadSha256 = downloadSha256
        self.decodedSha256 = decodedSha256
        self.downloadBytes = downloadBytes
        self.installedBytes = installedBytes
    }
}

/// One model's technical metadata on the file details page (`contract/MODELS.md#file-details`).
public struct ModelFileDetailEntry: Hashable, Sendable, Identifiable {
    public var id: String
    public var subject: ModelGuideSubject
    public var credits: String
    public var source: String
    public var licence: String
    public var installedBytes: Int64?
    public var transferBytes: Int64?
    public var files: [ModelFileDetailArtifact]

    public init(
        id: String,
        subject: ModelGuideSubject,
        credits: String,
        source: String,
        licence: String,
        installedBytes: Int64?,
        transferBytes: Int64?,
        files: [ModelFileDetailArtifact]
    ) {
        self.id = id
        self.subject = subject
        self.credits = credits
        self.source = source
        self.licence = licence
        self.installedBytes = installedBytes
        self.transferBytes = transferBytes
        self.files = files
    }
}

/// Pure, local-only builder for the technical "Model credits and file details" screen.
public struct ModelFileDetailsPlan: Hashable, Sendable {
    public var entries: [ModelFileDetailEntry]

    public init(entries: [ModelFileDetailEntry]) {
        self.entries = entries
    }

    public static func build(facts: ModelGuideFacts) -> ModelFileDetailsPlan {
        var entries: [ModelFileDetailEntry] = []

        if facts.cohereCapable {
            entries.append(fromDescriptor(
                ModelCatalog.cohereNano,
                subject: .cohereNano,
                credits: "CohereLabs/cohere-transcribe-2.0-nano (handy-computer/cohere-transcribe-2.0-nano-gguf Q4_K_M; transcribe.cpp 0.6.0, ggml 1.1.0)",
                licence: "Apache License 2.0 (weights), MIT License (runtime)"
            ))
        }

        if facts.parakeetCapable {
            entries.append(fromDescriptor(
                ModelCatalog.parakeet,
                subject: .parakeet,
                credits: "moondream/parakeet-ultra (NVIDIA Parakeet TDT 0.6B v3)",
                licence: "CC BY 4.0"
            ))
        }

        // Both transcription installers can fetch this detector, including on Nano-only devices.
        if facts.cohereCapable || facts.parakeetCapable {
            entries.append(fromDescriptor(
                ModelCatalog.vad,
                subject: .sileroVad,
                credits: "Silero Team — Silero VAD 6.3",
                licence: "MIT License"
            ))
        }

        if facts.speakersSupported {
            entries.append(fromDescriptor(
                ModelCatalog.diarization,
                subject: .tellSpeakersApart,
                credits: "NVIDIA Nemotron-3-Diarization",
                licence: "OpenMDW License Agreement 1.1"
            ))
            if facts.savedVoicesSupported {
                entries.append(fromDescriptor(
                    ModelCatalog.voiceprint,
                    subject: .recogniseVoices,
                    credits: "3D-Speaker CAM++",
                    licence: "Apache License 2.0"
                ))
            }
        }

        if facts.semanticSearchOffered {
            entries.append(fromDescriptor(
                ModelCatalog.semanticSearch,
                subject: .semanticSearch,
                credits: "Google EmbeddingGemma 2 (onnx-community/embeddinggemma-2-ONNX)",
                licence: "Apache License 2.0"
            ))
        }

        if facts.optionalTitleRefinementOffered {
            entries.append(fromDescriptor(
                ModelCatalog.titleRefinement,
                subject: .titleRefinement,
                credits: "Qwen3.5-0.8B (Q4_K_M; llama.cpp b12847)",
                licence: "Apache License 2.0 (weights), MIT License (runtime)"
            ))
        }

        if facts.appleSpeechAvailable && !facts.cohereCapable && !facts.parakeetCapable {
            entries.append(ModelFileDetailEntry(
                id: "apple-speech",
                subject: .appleSpeech,
                credits: "Apple SpeechAnalyzer / SpeechTranscriber",
                source: "iOS system assets",
                licence: "iOS Software License Agreement",
                installedBytes: nil,
                transferBytes: nil,
                files: []
            ))
        }

        return ModelFileDetailsPlan(entries: entries)
    }

    private static func fromDescriptor(
        _ descriptor: ModelDescriptor,
        subject: ModelGuideSubject,
        credits: String,
        licence: String
    ) -> ModelFileDetailEntry {
        ModelFileDetailEntry(
            id: descriptor.id,
            subject: subject,
            credits: credits,
            source: ModelCatalog.distHost,
            licence: licence,
            installedBytes: descriptor.artifactBytes,
            transferBytes: descriptor.downloadBytes,
            files: descriptor.artifacts.map { artifact in
                ModelFileDetailArtifact(
                    name: artifact.name,
                    address: artifact.download?.url,
                    downloadSha256: artifact.download?.sha256,
                    decodedSha256: artifact.sha256,
                    downloadBytes: artifact.download?.size,
                    installedBytes: artifact.size
                )
            }
        )
    }
}
