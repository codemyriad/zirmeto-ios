import SwiftUI
import ZirmetoEngine
import ZirmetoLlama
import ZirmetoNotebook

/// Builds `ModelGuideFacts` from live local app state with disk remaining-byte checks off the main actor.
@MainActor
enum ModelGuideFactsLoader {
    struct RemainingSnapshot: Sendable {
        var parakeet: Int64
        var cohere: Int64
        var speakers: Int64
        var voices: Int64
        var semanticSearch: Int64
        var titleRefinement: Int64 = ModelCatalog.titleRefinementBytes
        var diarizerInstalled: Bool = false
        var voiceprintInstalled: Bool = false
    }

    nonisolated static func readRemaining(in root: URL) async -> RemainingSnapshot {
        await Task.detached(priority: .utility) {
            let speech = ModelGuideFacts.speechTransfers(in: root)
            return RemainingSnapshot(
                parakeet: speech.parakeet,
                cohere: speech.cohere,
                speakers: ModelCatalog.diarization.remainingDownloadBytes(in: root),
                voices: ModelCatalog.voiceprint.remainingDownloadBytes(in: root),
                semanticSearch: ModelCatalog.semanticSearch.remainingDownloadBytes(in: root),
                titleRefinement: ModelCatalog.titleRefinement.remainingDownloadBytes(in: root),
                diarizerInstalled: ModelCatalog.diarization.ready(in: root),
                voiceprintInstalled: ModelCatalog.voiceprint.ready(in: root)
            )
        }.value
    }

    static func build(
        ports: SettingsAdapter,
        settings: SettingsStore,
        processing: ProcessingStore,
        library: LibraryStore,
        remaining: RemainingSnapshot,
        hasPendingRecordingOverride: Bool? = nil,
        llamaRuntimeAvailable: Bool = LlamaRuntime.isAvailable,
        availableMemoryBytes: Int64? = TranscriptionJob.availableMemory()
    ) -> ModelGuideFacts {
        let speech = ports.speechModels
        let displayRecognizer = speech?.displayRecognizer ?? ports.recognizer
        let parakeetCapable = speech?.parakeetCapable ?? (ports.recognizer == .parakeet)
        let cohereCapable = speech?.cohereCapable ?? (ports.recognizer == .cohereNano)

        let statuses = ports.modelStatuses
        let activeSpeechDownloadRecognizer: SpeechRecognizer? = {
            if let download = processing.models.download, download.part == .speech, download.failure == nil {
                return processing.models.activeSpeechDownloadRecognizer
            }
            if processing.progress.modelDownload?.part == .speech {
                return processing.state.running
                    .flatMap { processing.state.jobs[$0.noteID]?.recognizer }
                    .flatMap(SpeechRecognizer.init(rawValue:))
                    ?? processing.models.speechRecognizer
            }
            return nil
        }()
        let activeSpeechPercent: Int? = {
            switch statuses[.speech] {
            case .downloading(let fraction):
                return Int((min(max(fraction ?? 0, 0), 1) * 100).rounded(.down))
            case .checking:
                return 100
            default:
                return nil
            }
        }()

        let parakeetDownloadingPercent: Int? = {
            if let pct = speech?.parakeetInstallPercent { return pct }
            if activeSpeechDownloadRecognizer == .parakeet { return activeSpeechPercent }
            return nil
        }()
        let parakeetInstallation: ParakeetInstallation = {
            if let speech { return speech.installation }
            return ports.recognizer == .parakeet && statuses[.speech] == .ready ? .verified : .missing
        }()
        let parakeetRunnable = speech?.canChooseParakeet ?? (ports.recognizer == .parakeet && statuses[.speech] == .ready)
        let parakeetState = ModelGuideFacts.speechState(
            installation: parakeetInstallation,
            runnable: parakeetRunnable,
            selected: displayRecognizer == .parakeet,
            downloadingPercent: parakeetDownloadingPercent,
            remainingBytes: remaining.parakeet
        )

        let cohereDownloadingPercent: Int? = {
            if let speech {
                switch speech.cohereInstallState {
                case .downloading(let pct): return pct
                case .verifying: return 100
                case .idle, .failed: break
                }
            }
            if activeSpeechDownloadRecognizer == .cohereNano { return activeSpeechPercent }
            return nil
        }()
        let cohereInstallation: ParakeetInstallation = {
            if let speech { return speech.cohereInstallation }
            return ports.recognizer == .cohereNano && statuses[.speech] == .ready ? .verified : .missing
        }()
        let cohereRunnable = speech?.cohereRunnable ?? (ports.recognizer == .cohereNano && statuses[.speech] == .ready)
        let cohereState = ModelGuideFacts.speechState(
            installation: cohereInstallation,
            runnable: cohereRunnable,
            selected: displayRecognizer == .cohereNano,
            downloadingPercent: cohereDownloadingPercent,
            remainingBytes: remaining.cohere
        )

        let speakerStates = ModelGuideFacts.speakerBundleStates(
            aggregateStatus: statuses[.speakers],
            diarizerInstalled: remaining.diarizerInstalled,
            voiceprintInstalled: remaining.voiceprintInstalled,
            identifySpeakersEnabled: settings.identifySpeakers,
            diarizerRemainingBytes: remaining.speakers,
            voiceprintRemainingBytes: remaining.voices
        )

        let semanticStore = ports.semanticSearchModels
        let semanticState: ModelGuideInstallState = {
            guard let semanticStore else {
                return .notDownloaded(remainingBytes: remaining.semanticSearch)
            }
            switch semanticStore.installState {
            case .downloading(let pct):
                return .downloading(percent: pct)
            case .verifying:
                return .downloading(percent: 100)
            case .idle, .failed:
                // The files are here and being checked, as after a download.
                if semanticStore.installation == .checking { return .downloading(percent: 100) }
                return semanticStore.isInstalled
                    ? .downloaded
                    : .notDownloaded(remainingBytes: remaining.semanticSearch)
            }
        }()

        let titleStore = ports.localLLMModels
        let titleRefinementOffered = titleStore != nil
            && llamaRuntimeAvailable
            && TitleRefinementPolicy.fitsTitleOnlyModel(availableMemoryBytes: availableMemoryBytes)
        let titleRefinementState: ModelGuideInstallState = {
            guard let titleStore else {
                return .notDownloaded(remainingBytes: remaining.titleRefinement)
            }
            switch titleStore.installState {
            case .downloading(let pct):
                return .downloading(percent: pct)
            case .verifying:
                return .downloading(percent: 100)
            case .idle, .failed:
                if titleStore.installation == .checking { return .downloading(percent: 100) }
                return titleStore.isInstalled
                    ? .downloaded
                    : .notDownloaded(remainingBytes: remaining.titleRefinement)
            }
        }()

        let hasPendingRecording: Bool
        if let override = hasPendingRecordingOverride {
            hasPendingRecording = override
        } else if !processing.state.jobs.isEmpty {
            hasPendingRecording = true
        } else {
            hasPendingRecording = library.notes.contains { note in
                note.trashedAt == nil && !note.audioFilename.isEmpty && note.transcriptPreview == nil
            }
        }

        return ModelGuideFacts(
            parakeetCapable: parakeetCapable,
            parakeetState: parakeetState,
            cohereCapable: cohereCapable,
            cohereState: cohereState,
            appleSpeechAvailable: ports.platform.appleSpeech,
            speakersSupported: true,
            speakersState: speakerStates.speakers,
            identifySpeakersEnabled: settings.identifySpeakers,
            savedVoicesSupported: true,
            voicesState: speakerStates.voices,
            recogniseSavedVoicesEnabled: settings.recogniseSavedVoices,
            semanticSearchOffered: semanticStore != nil,
            semanticSearchState: semanticState,
            optionalTitleRefinementOffered: titleRefinementOffered,
            titleRefinementState: titleRefinementState,
            hasPendingRecording: hasPendingRecording
        )
    }
}

/// Offline model guide ("What can I download?"), reachable from Settings › Transcription and the model download screen.
/// Reads only bundled and local device state; never fetches, switches models, changes settings or starts downloads.
struct ModelGuideView: View {
    var hasPendingRecordingOverride: Bool? = nil
    let onOpenFileDetails: () -> Void

    @Environment(SettingsAdapter.self) private var ports
    @Environment(SettingsStore.self) private var settings
    @Environment(ProcessingStore.self) private var processing
    @Environment(LibraryStore.self) private var library
    @Environment(\.modelRoot) private var modelRoot
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var typeSize

    @State private var remaining: ModelGuideFactsLoader.RemainingSnapshot?

    private var facts: ModelGuideFacts {
        let snapshot = remaining ?? .init(
            parakeet: ModelCatalog.parakeetBytes,
            cohere: ModelCatalog.cohereNanoBytes,
            speakers: ModelCatalog.speakerBytes,
            voices: ModelCatalog.voiceprintBytes,
            semanticSearch: ModelCatalog.semanticSearchBytes
        )
        return ModelGuideFactsLoader.build(
            ports: ports,
            settings: settings,
            processing: processing,
            library: library,
            remaining: snapshot,
            hasPendingRecordingOverride: hasPendingRecordingOverride
        )
    }

    var body: some View {
        let plan = ModelGuidePlan.build(facts: facts)
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                ForEach(plan.sections) { section in
                    sectionView(section)
                }
                Button(action: onOpenFileDetails) {
                    HStack(spacing: 8) {
                        Text(ModelGuideCopy.details)
                            .font(.body.weight(.medium))
                            .foregroundStyle(Color.accentInk)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.forward")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity, minHeight: HitTarget.minimum, alignment: .leading)
                    .cardBackground(radius: 18)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(.isLink)
                .accessibilityIdentifier("modelGuideFileDetails")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .readableWidth()
        }
        .background(Color.paper)
        .navigationTitle(ModelGuideCopy.title)
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("modelGuideScroll")
        .task {
            remaining = await ModelGuideFactsLoader.readRemaining(in: modelRoot)
        }
    }

    @ViewBuilder
    private func sectionView(_ section: ModelGuideSection) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(heading(for: section.id))
                .font(.headline)
                .foregroundStyle(Color.ink)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("modelGuideSection-\(section.id.rawValue)")

            VStack(alignment: .leading, spacing: 12) {
                switch section.id {
                case .nano:
                    bodyText(ModelGuideCopy.nano)
                    ForEach(section.entries) { entry in
                        modelRow(entry)
                    }
                    if section.showsNanoTradeoff {
                        footnoteText(CohereNanoCopy.tradeoffNote)
                            .accessibilityIdentifier("modelGuideNanoTradeoff")
                    }

                case .ready:
                    if section.showsRecordFirstLine {
                        bodyText(ModelGuideCopy.readyRecordFirst)
                            .accessibilityIdentifier("modelGuideRecordFirst")
                    }
                    ForEach(section.entries) { entry in
                        modelRow(entry)
                    }

                case .speech:
                    ForEach(Array(section.entries.enumerated()), id: \.element.id) { index, entry in
                        if index > 0 { Divider() }
                        VStack(alignment: .leading, spacing: 6) {
                            modelRow(entry)
                            if entry.includesParakeetDescription {
                                bodyText(ModelGuideCopy.parakeet)
                            }
                            if entry.includesLanguages, let languages = languageList(for: entry.subject) {
                                footnoteText(languages)
                                    .accessibilityIdentifier("modelGuideLanguages-\(entry.subject.rawValue)")
                            }
                        }
                    }
                    if section.showsNoAutoRouting {
                        Divider()
                        footnoteText(ModelGuideCopy.noAutoRouting)
                            .accessibilityIdentifier("modelGuideNoAutoRouting")
                    }

                case .speakers:
                    bodyText(ModelGuideCopy.tellSpeakersApartDescription)
                    if let tellApart = section.entries.first(where: { $0.subject == .tellSpeakersApart }) {
                        modelRow(tellApart)
                    }
                    if section.showsSavedVoicesExplanation {
                        Divider()
                        bodyText(ModelGuideCopy.voices)
                        if let voices = section.entries.first(where: { $0.subject == .recogniseVoices }) {
                            modelRow(voices)
                        }
                    }

                case .search:
                    bodyText(ModelGuideCopy.words)
                    if section.showsSemanticSearchExplanation {
                        Divider()
                        bodyText(ModelGuideCopy.search)
                        ForEach(section.entries) { entry in
                            modelRow(entry)
                        }
                    }

                case .titles:
                    bodyText(ModelGuideCopy.draft)
                    if section.showsTitleRefinement {
                        Divider()
                        bodyText(ModelGuideCopy.refine)
                        ForEach(section.entries) { entry in
                            modelRow(entry)
                        }
                    }

                case .wifi:
                    bodyText(ModelGuideCopy.wait)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardBackground(radius: 18)
        }
    }

    @ViewBuilder
    private func modelRow(_ entry: ModelGuideModelEntry) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
        VStack(alignment: .leading, spacing: 4) {
            layout {
                Text(subjectTitle(entry.subject))
                    .font(.body.weight(.medium))
                    .foregroundStyle(Color.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(statusLabel(entry.status))
                    .font(.subheadline)
                    .foregroundStyle(statusColor(entry.status))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let remainingBytes = entry.status.remainingBytes, remainingBytes > 0 {
                Text(ModelGuideCopy.remaining.replacingOccurrences(
                    of: "{size}",
                    with: SizeCopy.transfer(.init(bytes: remainingBytes), locale: locale)
                ))
                .font(.footnote)
                .foregroundStyle(Color.muted)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("modelGuideRow-\(entry.subject.rawValue)")
    }

    private func bodyText(_ text: String) -> some View {
        Text(text)
            .font(.body)
            .foregroundStyle(Color.ink)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func footnoteText(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(Color.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func heading(for section: ModelGuideSectionID) -> String {
        switch section {
        case .nano: ModelGuideCopy.nanoQuestion
        case .ready: ModelGuideCopy.readyQuestion
        case .speech: ModelGuideCopy.speechQuestion
        case .speakers: ModelGuideCopy.speakersQuestion
        case .search: ModelGuideCopy.searchQuestion
        case .titles: ModelGuideCopy.titlesQuestion
        case .wifi: ModelGuideCopy.wifiQuestion
        }
    }

    private func subjectTitle(_ subject: ModelGuideSubject) -> String {
        switch subject {
        case .cohereNano: CohereNanoCopy.name
        case .parakeet: SettingsPhase2Copy.parakeet
        case .tellSpeakersApart: SettingsPhase2Copy.tellApart
        case .recogniseVoices: SettingsPhase2Copy.recognise
        case .semanticSearch: SemanticSearchCopy.name
        case .titleRefinement: SummaryCopy.modelName
        case .sileroVad: "Silero VAD"
        case .appleSpeech: ModelPart.speech.settingsLabel
        }
    }

    private func languageList(for subject: ModelGuideSubject) -> String? {
        switch subject {
        case .cohereNano: ModelGuideCopy.nanoLanguages
        case .parakeet: ModelGuideCopy.parakeetLanguages
        default: nil
        }
    }

    private func statusLabel(_ status: ModelGuideInstallState) -> String {
        switch status {
        case .inUse: ModelGuideCopy.statusInUse
        case .downloaded: ModelGuideCopy.statusDownloaded
        case .downloading(let percent):
            ModelGuideCopy.statusDownloading.replacingOccurrences(of: "{percent}", with: String(percent))
        case .notDownloaded: ModelGuideCopy.statusNotDownloaded
        case .needsTellApart: ModelGuideCopy.statusNeedsTellApart
        case .offUntilTellApart: ModelGuideCopy.statusOffUntilTellApart
        }
    }

    private func statusColor(_ status: ModelGuideInstallState) -> Color {
        switch status {
        case .inUse, .downloaded: Tone.ok.color
        case .downloading: Tone.info.color
        case .notDownloaded, .needsTellApart, .offUntilTellApart: Color.muted
        }
    }
}
