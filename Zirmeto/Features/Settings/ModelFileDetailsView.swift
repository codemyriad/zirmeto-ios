import SwiftUI
import ZirmetoEngine
import ZirmetoNotebook

/// Technical details for models ("Model credits and file details"): credits, source, selectable file addresses,
/// compressed and decoded SHA-256 checksums, installed footprint (separate from transfer), and local licence texts.
struct ModelFileDetailsView: View {
    @Environment(SettingsAdapter.self) private var ports
    @Environment(SettingsStore.self) private var settings
    @Environment(ProcessingStore.self) private var processing
    @Environment(LibraryStore.self) private var library
    @Environment(\.modelRoot) private var modelRoot
    @Environment(\.locale) private var locale

    @State private var noticeText: LicenseText?

    private var facts: ModelGuideFacts {
        ModelGuideFactsLoader.build(
            ports: ports,
            settings: settings,
            processing: processing,
            library: library,
            remaining: .init(
                parakeet: ModelCatalog.parakeetBytes,
                cohere: ModelCatalog.cohereNanoBytes,
                speakers: ModelCatalog.speakerBytes,
                voices: ModelCatalog.voiceprintBytes,
                semanticSearch: ModelCatalog.semanticSearchBytes
            )
        )
    }

    var body: some View {
        let plan = ModelFileDetailsPlan.build(facts: facts)
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                ForEach(plan.entries) { entry in
                    entryCard(entry)
                }

                if let noticeText {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(ModelGuideCopy.detailsLicence)
                            .font(.headline)
                            .foregroundStyle(Color.ink)
                            .accessibilityAddTraits(.isHeader)
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(Array(noticeText.paragraphs.enumerated()), id: \.offset) { _, paragraph in
                                Text(verbatim: paragraph)
                                    .font(.footnote)
                                    .foregroundStyle(Color.muted)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .padding(16)
                        .cardBackground(radius: 18)
                    }
                    .accessibilityIdentifier("modelFileDetailsNotices")
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .readableWidth()
        }
        .background(Color.paper)
        .navigationTitle(ModelGuideCopy.details)
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("modelFileDetailsScroll")
        .task {
            if let text = try? await LicensesView.text(.models, models: modelRoot) {
                noticeText = LicenseText(entry: .models, text: text)
            }
        }
    }

    @ViewBuilder
    private func entryCard(_ entry: ModelFileDetailEntry) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(subjectTitle(entry.subject))
                .font(.headline)
                .foregroundStyle(Color.ink)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)

            VStack(alignment: .leading, spacing: 10) {
                labeledRow(ModelGuideCopy.detailsCredits, value: entry.credits)
                labeledRow(ModelGuideCopy.detailsSource, value: entry.source)
                if let installed = entry.installedBytes {
                    labeledRow(ModelGuideCopy.detailsInstalled, value: SizeCopy.text(installed, locale: locale))
                }
                labeledRow(ModelGuideCopy.detailsLicence, value: entry.licence)

                ForEach(entry.files) { file in
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: file.name)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Color.ink)
                            .textSelection(.enabled)
                        if let address = file.address {
                            labeledMonoRow(ModelGuideCopy.detailsAddress, value: address)
                        }
                        if let downloadSha = file.downloadSha256 {
                            labeledMonoRow(
                                ModelGuideCopy.detailsChecksum,
                                value: "\(downloadSha)\n\(file.decodedSha256)"
                            )
                        } else {
                            labeledMonoRow(ModelGuideCopy.detailsChecksum, value: file.decodedSha256)
                        }
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardBackground(radius: 18)
        }
        .accessibilityIdentifier("modelFileDetails-\(entry.id)")
    }

    private func labeledRow(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.muted)
            Text(verbatim: value)
                .font(.subheadline)
                .foregroundStyle(Color.ink)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func labeledMonoRow(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.muted)
            Text(verbatim: value)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(Color.ink)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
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
}
