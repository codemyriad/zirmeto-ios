import SwiftUI
import ZirmetoEngine
import ZirmetoNotebook

/// A route-backed full-screen offer preserves navigation restoration and returns to its caller on Close.
struct ModelDownloadView: View {
    let noteID: UUID?
    var part: ModelPart? = nil
    var parakeetOnly = false
    var declineTurnsOff = false
    @Environment(\.dismiss) private var dismiss
    @State private var presented = false
    @State private var didPresent = false

    var body: some View {
        Color.paper.ignoresSafeArea()
            .navigationBarBackButtonHidden()
            .toolbar(.hidden, for: .navigationBar)
            .onAppear {
                guard !didPresent else { return }
                didPresent = true
                presented = true
            }
            .fullScreenCover(isPresented: $presented, onDismiss: { dismiss() }) {
                ModelDownloadModal(noteID: noteID, part: part, parakeetOnly: parakeetOnly, declineTurnsOff: declineTurnsOff)
            }
    }
}

private enum ModelDownloadDestination: Hashable {
    case guide
    case fileDetails
}

private struct ModelDownloadModal: View {
    let noteID: UUID?
    let part: ModelPart?
    let parakeetOnly: Bool
    let declineTurnsOff: Bool
    @Environment(ProcessingStore.self) private var processing
    @Environment(\.dismiss) private var dismiss
    @State private var model: ModelDownloadModel?
    @State private var modalPath: [ModelDownloadDestination] = []

    var body: some View {
        NavigationStack(path: $modalPath) {
            Group {
                if let model, let plan = model.plan {
                    ModelDownloadContent(model: model, plan: plan)
                } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            }
            .background(Color.paper)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(NoteCopy.close, systemImage: "xmark") {
                        if let model { model.close() } else { dismiss() }
                    }
                    .disabled(model?.busy == true)
                    .accessibilityIdentifier("closeModelDownload")
                }
            }
            .navigationDestination(for: ModelDownloadDestination.self) { destination in
                switch destination {
                case .guide:
                    ModelGuideView(hasPendingRecordingOverride: noteID != nil) {
                        modalPath.append(.fileDetails)
                    }
                case .fileDetails:
                    ModelFileDetailsView()
                }
            }
        }
        .interactiveDismissDisabled(model?.busy == true)
        .task {
            guard model == nil else { return }
            guard let ports = parakeetOnly ? processing.parakeetDownload : processing.modelDownload else { dismiss(); return }
            let model = ModelDownloadModel(noteID: noteID, ports: ports, part: part, declineTurnsOff: declineTurnsOff)
            model.onEffect = { effect in
                switch effect {
                case .close: dismiss()
                case .openLicenses: modalPath.append(.fileDetails)
                case .openGuide: modalPath.append(.guide)
                }
            }
            self.model = model
            await model.load()
        }
        .onDisappear { model?.disappeared() }
    }
}

private struct ModelDownloadContent: View {
    let model: ModelDownloadModel
    let plan: ModelDownloadPlan
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.horizontalSizeClass) private var sizeClass
    @ScaledMetric(relativeTo: .largeTitle) private var titleSize: CGFloat = 30
    @State private var breakdownExpanded = true
    private var pad: Bool { sizeClass == .regular }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(pad ? SettingsPhase2Copy.offerTitleIpad : SettingsPhase2Copy.offerTitleIphone)
                        .font(.system(size: titleSize, weight: .bold)).foregroundStyle(Color.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader).accessibilityIdentifier("modelDownloadTitle")

                    benefitText
                        .font(.body).foregroundStyle(Color.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("modelDownloadBenefit")

                    Button(action: model.openGuide) {
                        Text(ModelGuideCopy.offerGuideLink)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Color.accentInk)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, minHeight: HitTarget.minimum, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(model.busy)
                    .accessibilityAddTraits(.isLink)
                    .accessibilityIdentifier("modelDownloadGuide")

                    DisclosureGroup(isExpanded: $breakdownExpanded) {
                        VStack(spacing: 0) {
                            ForEach(Array(plan.displayParts.enumerated()), id: \.element) { index, part in
                                if index > 0 { Divider().padding(.leading, 16) }
                                let layout = typeSize.isAccessibilitySize
                                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                                    : AnyLayout(HStackLayout(spacing: 12))
                                layout {
                                    Text(part.label).font(.body).foregroundStyle(Color.ink)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    if let bytes = plan.displayBytes[part] {
                                        Text(SizeCopy.transfer(.init(bytes: bytes), locale: locale))
                                            .font(.subheadline.monospacedDigit()).foregroundStyle(Color.muted)
                                    }
                                }
                                .padding(.horizontal, 16).padding(.vertical, 14)
                                .accessibilityElement(children: .combine)
                            }
                        }
                    } label: {
                        HStack {
                            Text(SettingsPhase2Copy.moreDetail)
                                .font(.subheadline.weight(.medium)).foregroundStyle(Color.ink)
                            Spacer(minLength: 8)
                            if let total = plan.totalTransferSize {
                                Text(SizeCopy.transfer(total, locale: locale))
                                    .font(.subheadline.monospacedDigit()).foregroundStyle(Color.muted)
                            }
                        }
                        .padding(.horizontal, 16).padding(.vertical, 14)
                    }
                    .tint(Color.muted)
                    .cardBackground(radius: 22)
                    .accessibilityIdentifier("modelDownloadBreakdown")

                    if let remaining = plan.remainingDownloadBytes, remaining > 0,
                       let transfer = plan.remainingTransferSize {
                        let size = SizeCopy.transfer(transfer, locale: locale).replacingOccurrences(of: " ", with: "\u{00A0}")
                        Text(ModelGuideCopy.remaining.replacingOccurrences(of: "{size}", with: size))
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Color.ink)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("modelDownloadRemaining")
                    }

                    if let language = model.speechLanguage {
                        // D59 (2): Apple Speech hears only the language set in Settings.
                        Text("Zirmeto recognises speech in \(name(of: language)). To transcribe another language, change it in Settings › Speech language.", tableName: "Transcription", comment: "On the consent screen of devices that use Apple’s speech models. %@ is the speech language’s name, e.g. Italian (Italy). ‘Settings › Speech language’ names the screen and the setting.")
                            .font(.subheadline).foregroundStyle(Color.muted)
                            .accessibilityIdentifier("speechLanguageLine")
                    }

                    Button(action: model.openSources) {
                        spaceAndDetails
                            .font(.subheadline).foregroundStyle(Color.muted)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, minHeight: HitTarget.minimum, alignment: .topLeading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(model.busy)
                    .accessibilityAddTraits(.isLink)
                    .accessibilityIdentifier("modelDownloadSources")

                    if typeSize.isAccessibilitySize { ModelDownloadActions(model: model) }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8).padding(.bottom, 16)
            }
            .scrollBounceBehavior(.basedOnSize)
            if !typeSize.isAccessibilitySize { ModelDownloadActions(model: model) }
        }
        .padding(.horizontal, 20).padding(.bottom, 24)
        .readableWidth()
    }

    /// Applicable benefit copy per `contract/MODELS.md#download-sheet`, followed by `offline` when not already stated.
    private var benefitText: Text {
        if plan.missing.contains(.speech) {
            switch plan.recognizer {
            case .parakeet:
                return Text(ModelGuideCopy.parakeet)
            case .cohereNano:
                return Text(ModelGuideCopy.nanoOffer)
            case .appleSpeech, .whistle:
                return Text("Zirmeto needs a one-time download. After that, recognising words and telling voices apart happen on this device, even offline. Your audio stays here.", tableName: "Transcription")
            }
        }
        let hasSpeakers = plan.displayParts.contains(.speakers)
        let hasVoices = plan.displayParts.contains(.voices)
        var parts: [String] = []
        if hasSpeakers { parts.append(ModelGuideCopy.tellSpeakersApartDescription) }
        if hasVoices { parts.append(ModelGuideCopy.voices) }
        parts.append(ModelGuideCopy.offline)
        return Text(parts.joined(separator: " "))
    }

    /// The space line with "Model credits and file details" styled as an inline link immediately after the checksum sentence.
    private var spaceAndDetails: Text {
        let space = SettingsPhase2Copy.offerSpace.replacingOccurrences(of: "{size}", with: SizeCopy.text(plan.requiredFreeBytes, locale: locale))
        var result = AttributedString(space + " ")
        var link = AttributedString(ModelGuideCopy.details)
        link.foregroundColor = Color.accentInk
        link.font = .subheadline.weight(.medium)
        result += link
        return Text(result)
    }

    /// The language's name as the Settings picker shows it, in the app's language.
    private func name(of identifier: String) -> String { locale.localizedString(forIdentifier: identifier) ?? identifier }
}

private struct ModelDownloadActions: View {
    let model: ModelDownloadModel
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(spacing: 10) {
            if let bytes = model.noSpaceBytes {
                Banner(spec: Notices.download(.notEnoughStorage, requiredFreeBytes: bytes, announce: true),
                       primaryAction: false,
                       onAction: { _ in Task { await model.download() } })
                    .padding(.bottom, 6)
            }
            Button { Task { await model.download() } } label: {
                ZStack {
                    primaryLabel.opacity(model.busy ? 0 : 1)
                    if model.busy { ProgressView().tint(.onAccent) }
                }
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(model.busy).accessibilityIdentifier("modelDownloadPrimary")
            Button(action: model.notNow) {
                Text(model.withNote ? SettingsPhase2Copy.offerNotNow : SettingsPhase2Copy.notNow)
            }
            .font(.body.weight(.medium)).tint(.ink)
            .frame(maxWidth: .infinity, minHeight: HitTarget.minimum)
            .disabled(model.busy).accessibilityIdentifier("modelDownloadNotNow")
            if model.withNote {
                Text(ModelGuideCopy.wait)
                    .font(.footnote)
                    .foregroundStyle(Color.muted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("modelDownloadWait")
            }
        }
    }

    private var primaryLabel: Text {
        if let remaining = model.plan?.remainingTransferSize, !model.identifiesSpeakers, !model.withNote {
            let size = SizeCopy.transfer(remaining, locale: locale)
            return Text("Download \(size)", tableName: "Transcription", comment: "Model download button without a note showing the rounded-up transfer size, e.g. 'Download 390 MB'")
        }
        if model.identifiesSpeakers { return Text("Download and identify speakers", tableName: "Transcription") }
        if model.withNote { return Text(SettingsPhase2Copy.offerDownload) }
        return Text("Download", tableName: "Transcription")
    }
}

extension ModelPart {
    /// The part's name on the model download screen.
    var label: String {
        switch self {
        case .speech: SettingsPhase2Copy.offerSpeech
        case .speakers: SettingsPhase2Copy.offerTellApart
        case .voices: SettingsPhase2Copy.offerRecognise
        }
    }
}
