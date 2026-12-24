import SwiftUI
import ZirmetoEngine
import ZirmetoNotebook

/// The shared phone Settings map, with choices and model details one layer below it.
struct SettingsView: View {
    var page: SettingsPage? = nil
    @Environment(ProcessingStore.self) private var processing
    @Environment(SettingsStore.self) private var settings
    #if DEBUG
    @Environment(\.modelInstallRecorder) private var installRecorder
    #endif
    @Environment(SettingsAdapter.self) private var ports
    @Environment(Router.self) private var router
    @Environment(\.scenePhase) private var scenePhase
    @State private var model: SettingsModel?
    @State private var loaded = false
    @State private var pendingLoads = 0

    private var pageTitle: String {
        switch page {
        case .transcription: SettingsPhase2Copy.transcription
        case .speakers: SettingsPhase2Copy.speakers
        case .about: SettingsPhase2Copy.about
        case .backup: SettingsPhase2Copy.backup
        case nil: String(localized: "Settings", table: "Settings")
        }
    }

    var body: some View {
        Group {
            if let model { SettingsForm(model: model, page: page) } else { Color.paper }
        }
        .paperListBackground()
        .overlay(alignment: .topLeading) {
            if loaded { UITestStateMarker(identifier: "settingsLoaded", value: page?.rawValue ?? "map") }
            #if DEBUG
            if let recorder = installRecorder {
                let installing = processing.models.isInstalling
                let download = processing.models.download
                let snapshot = recorder.snapshot
                if !snapshot.requested.isEmpty {
                    UITestStateMarker(identifier: "modelInstallRequested",
                                      value: snapshot.requested.map(\.rawValue).joined(separator: ","))
                    if !installing, download == nil, snapshot.completed.isEmpty {
                        UITestStateMarker(identifier: "modelInstallCancelled", value: "cancelled")
                    }
                    if !installing, download == nil, !snapshot.completed.isEmpty {
                        let consent: [ModelPart] = (settings.downloadsAllowed ? [.speech] : [])
                            + (settings.speakerDownloadsAllowed ? [.speakers] : [])
                        UITestStateMarker(identifier: "modelInstallCompleted", value:
                            "requested=\(snapshot.requested.map(\.rawValue).joined(separator: ","));"
                            + "completed=\(snapshot.completed.map(\.rawValue).joined(separator: ","));"
                            + "consented=\(consent.map(\.rawValue).joined(separator: ","))")
                    }
                }
            }
            #endif
        }
        .navigationTitle(pageTitle).navigationBarTitleDisplayMode(.inline)
        .task {
            loaded = false
            pendingLoads += 1
            let model = self.model ?? SettingsModel(ports: ports)
            model.onEffect = { [router] effect in
                switch effect {
                case .open(let route): router.push(route)
                case .openNotificationSettings: NoticesStore.openNotificationSettings()
                case .openAppLanguageSettings: openSystemSettings()
                }
            }
            self.model = model
            await model.appeared()
            pendingLoads -= 1
            loaded = pendingLoads == 0
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, let model {
                loaded = false
                pendingLoads += 1
                Task {
                    await model.resumed()
                    pendingLoads -= 1
                    loaded = pendingLoads == 0
                }
            }
        }
    }
}

private struct SettingsForm: View {
    @State private var backupExport = ArchiveExportModel()
    @State private var pendingCohereRemoval = false
    @State private var isRemovingCohere = false
    @State private var pendingSemanticRemoval = false
    @State private var pendingLocalLLMRemoval = false
    @State private var pendingSummaryModelRemoval = false
    let model: SettingsModel
    let page: SettingsPage?
    @Environment(ProcessingStore.self) private var processing
    @Environment(SettingsStore.self) private var settings
    @Environment(SettingsAdapter.self) private var ports
    @Environment(Router.self) private var router
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.horizontalSizeClass) private var sizeClass

    private var pad: Bool { sizeClass == .regular }
    private var privacy: String {
        (pad ? LibraryWave5Copy.firstRunPrivacyIpad : LibraryWave5Copy.firstRunPrivacyIphone)
            + " " + LibraryWave5Copy.firstRunPrivacyBackups
    }

    var body: some View {
        Form {
            switch page {
            case nil: map
            case .transcription: transcription
            case .speakers: speakers
            case .about: about
            case .backup: BackupSection(archiveExport: backupExport)
            }
        }
        .listRowBackground(Color.card)
        .listRowSeparatorTint(Color.line)
        .readableListWidth()
        .shareSheet(item: $backupExport.shareItem)
        .alert(
            model.pendingRemoval.map { removalTitle(for: $0.part) } ?? "",
            isPresented: Binding(
                get: { model.pendingRemoval != nil },
                set: { if !$0 { model.cancelRemoveModel() } }
            ),
            presenting: model.pendingRemoval
        ) { prompt in
            Button(SettingsPhase2Copy.cancel, role: .cancel) { model.cancelRemoveModel() }
            Button(SettingsPhase2Copy.confirmRemoveModelPrimary, role: .destructive) {
                Task { await model.confirmRemoveModel(prompt) }
            }
        } message: { prompt in
            Text(SettingsPhase2Copy.confirmRemoveModelBody.replacingOccurrences(
                of: "{size}", with: SizeCopy.text(prompt.installedBytes, locale: locale)))
        }
        .alert(
            SettingsPhase2Copy.confirmRemoveModelTitle.replacingOccurrences(of: "{model}", with: CohereNanoCopy.name),
            isPresented: $pendingCohereRemoval
        ) {
            Button(SettingsPhase2Copy.cancel, role: .cancel) { pendingCohereRemoval = false }
            Button(SettingsPhase2Copy.confirmRemoveModelPrimary, role: .destructive) {
                pendingCohereRemoval = false
                guard !isRemovingCohere else { return }
                isRemovingCohere = true
                Task {
                    defer { isRemovingCohere = false }
                    _ = try? await ports.removeCohereNano()
                }
            }
        } message: {
            Text(SettingsPhase2Copy.confirmRemoveModelBody.replacingOccurrences(
                of: "{size}", with: SizeCopy.text(ModelCatalog.cohereNanoModel.size, locale: locale)))
        }
        .alert(
            SettingsPhase2Copy.confirmRemoveModelTitle.replacingOccurrences(of: "{model}", with: SemanticSearchCopy.name),
            isPresented: $pendingSemanticRemoval
        ) {
            Button(SettingsPhase2Copy.cancel, role: .cancel) { pendingSemanticRemoval = false }
            Button(SettingsPhase2Copy.confirmRemoveModelPrimary, role: .destructive) {
                pendingSemanticRemoval = false
                guard let semantic = ports.semanticSearchModels else { return }
                Task { _ = await semantic.remove() }
            }
        } message: {
            Text(SettingsPhase2Copy.confirmRemoveModelBody.replacingOccurrences(
                of: "{size}", with: SizeCopy.text(ModelCatalog.semanticSearchInstalledBytes, locale: locale)))
        }
        .alert(
            SettingsPhase2Copy.confirmRemoveModelTitle.replacingOccurrences(of: "{model}", with: SummaryCopy.modelName),
            isPresented: $pendingLocalLLMRemoval
        ) {
            Button(SettingsPhase2Copy.cancel, role: .cancel) { pendingLocalLLMRemoval = false }
            Button(SettingsPhase2Copy.confirmRemoveModelPrimary, role: .destructive) {
                pendingLocalLLMRemoval = false
                guard let localLLM = ports.localLLMModels else { return }
                Task { _ = await localLLM.remove() }
            }
        } message: {
            Text(SettingsPhase2Copy.confirmRemoveModelBody.replacingOccurrences(
                of: "{size}", with: SizeCopy.text(ports.localLLMModels?.model.artifactBytes ?? ModelCatalog.titleRefinementInstalledBytes, locale: locale)))
        }
        .alert(
            SettingsPhase2Copy.confirmRemoveModelTitle.replacingOccurrences(of: "{model}", with: SummaryCopy.title),
            isPresented: $pendingSummaryModelRemoval
        ) {
            Button(SettingsPhase2Copy.cancel, role: .cancel) { pendingSummaryModelRemoval = false }
            Button(SettingsPhase2Copy.confirmRemoveModelPrimary, role: .destructive) {
                pendingSummaryModelRemoval = false
                guard let summaryModel = ports.summaryModels else { return }
                Task { _ = await summaryModel.remove() }
            }
        } message: {
            Text(SettingsPhase2Copy.confirmRemoveModelBody.replacingOccurrences(
                of: "{size}", with: SizeCopy.text(ports.summaryModels?.model.artifactBytes ?? 0, locale: locale)))
        }
        // Pushing a detail page also disappears this form. Only leaving the Backup route cancels its work.
        .onDisappear { cancelExportIfClosed() }
        .onChange(of: router.path) { _, _ in cancelExportIfClosed() }
    }

    private func cancelExportIfClosed() {
        if !router.path.contains(.settingsPage(.backup)) { backupExport.cancel() }
    }

    private func removalTitle(for part: ModelPart) -> String {
        let name = part == .speech ? SettingsPhase2Copy.parakeet : part.settingsLabel
        return SettingsPhase2Copy.confirmRemoveModelTitle.replacingOccurrences(of: "{model}", with: name)
    }

    private var map: some View {
        Group {
            Section {
                topic(SettingsPhase2Copy.transcription, answer: "", icon: "text.bubble", page: .transcription, id: "transcriptionRow")
                topic(SettingsPhase2Copy.speakers, answer: settings.identifySpeakers ? SettingsPhase2Copy.on : SettingsPhase2Copy.off,
                      icon: "person.2", page: .speakers, id: "speakersRow")
                voicesRow
            } header: { Text(SettingsPhase2Copy.transcripts) } footer: {
                Text(privacy).fixedSize(horizontal: false, vertical: true)
            }
            .listRowBackground(Color.card)
            .listRowSeparatorTint(Color.line)
            Section {
                topic(SettingsPhase2Copy.backup, answer: settings.cloudBackup ? SettingsPhase2Copy.icloud : SettingsPhase2Copy.off,
                      icon: "icloud", page: .backup, id: "backupRow")
                Button(action: model.openTrash) {
                    SettingsAnswerRow(title: SettingsPhase2Copy.trash, answer: SettingsPhase2Copy.meetingCount(model.trash), icon: "trash")
                }.accessibilityIdentifier("recentlyDeletedRow")
            } header: { Text(SettingsPhase2Copy.meetings) } footer: {
                Text(SettingsPhase2Copy.libraryStats
                    .replacingOccurrences(of: "{meetings}", with: SettingsPhase2Copy.meetingCount(model.library.notes))
                    .replacingOccurrences(of: "{hours}", with: audioDuration))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("libraryStats")
            }
            .listRowBackground(Color.card)
            .listRowSeparatorTint(Color.line)
            Section {
                Button(action: model.openAppLanguage) {
                    SettingsAnswerRow(title: SettingsPhase2Copy.language,
                                      answer: AppLanguageSection.name(of: Bundle.main.preferredLocalizations.first ?? "en"), icon: "globe")
                }
                .accessibilityHint(Text("Opens Zirmeto in the Settings app", tableName: "Settings"))
                .accessibilityIdentifier("appLanguageRow")
            } header: { Text(SettingsPhase2Copy.app) }
            .listRowBackground(Color.card)
            .listRowSeparatorTint(Color.line)
            Section {
                Button { router.push(.settingsPage(.about)) } label: {
                    Group {
                        if typeSize.isAccessibilitySize {
                            // Keep the disclosure beside the mark so long translations use the card's full width.
                            VStack(alignment: .leading, spacing: 12) {
                                HStack {
                                    PineconeMark(drawnHeight: 28, frameSize: SettingsAnswerRow.iconSize)
                                    Spacer()
                                    Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(SettingsPhase2Copy.nameVersion.replacingOccurrences(of: "{version}", with: model.version))
                                        .foregroundStyle(Color.ink)
                                    Text(SettingsPhase2Copy.aboutSubtitle).font(.subheadline).foregroundStyle(Color.muted)
                                }.fixedSize(horizontal: false, vertical: true)
                            }
                        } else {
                            HStack(spacing: 12) {
                                PineconeMark(drawnHeight: 28, frameSize: SettingsAnswerRow.iconSize)
                                SettingsRowLabel(title: SettingsPhase2Copy.nameVersion.replacingOccurrences(of: "{version}", with: model.version),
                                                 subtitle: SettingsPhase2Copy.aboutSubtitle)
                            }
                        }
                    }
                    .padding(.vertical, typeSize.isAccessibilitySize ? 6 : 0)
                }.accessibilityIdentifier("aboutRow")
            }
            .listRowBackground(Color.card)
            .listRowSeparatorTint(Color.line)
            SettingsNoticesSection()
        }
    }

    private var audioDuration: String {
        if Int64(max(0, model.library.duration) * 1000) == 0 { return SettingsPhase2Copy.audioHours(0) }
        return model.library.duration >= 3600
            ? SettingsPhase2Copy.audioHours(Int(model.library.duration / 3600))
            : MarkdownDate.duration(Int64(max(0, model.library.duration) * 1000), locale: locale,
                underMinute: String(localized: "under 1 min", table: "Export"),
                minutes: String(localized: "{m} min", table: "Export"),
                hours: String(localized: "{h} h {mm} min", table: "Export")) ?? ""
    }

    private var transcription: some View {
        @Bindable var settings = settings
        return Group {
            Section {
                if let store = ports.speechModels, store.cohereCapable || store.parakeetCapable {
                    SpeechChoicesView(store: store, rows: model.models,
                                      canRemoveParakeet: model.canRemove(.speech),
                                      onRemoveParakeet: { model.requestRemoveModel(.speech) },
                                      canRemoveCohere: ports.canRemoveCohereNano && !isRemovingCohere,
                                      onRemoveCohere: { pendingCohereRemoval = true },
                                      cohereFailed: processing.models.failures[.speech] != nil && processing.models.speechFailureRecognizer == .cohereNano && store.cohereInstallation != .verified,
                                      onCancelCohere: { processing.models.cancel() })
                } else {
                    ForEach(model.models.filter { $0.part == .speech }) { row in
                        ModelRowView(row: row,
                                     onRemove: model.canRemove(row.part) ? { model.requestRemoveModel(row.part) } : nil) {
                            model.openModel(.speech)
                        }
                    }
                }
                if model.showsSpeechLanguage { SpeechLanguagePicker(model: model, language: $settings.speechLanguage) }
            } header: { Text(SettingsPhase2Copy.forNew) } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    if model.speechRemovedFallbackVisible {
                        Text(SettingsPhase2Copy.parakeetRemovedFallback)
                            .accessibilityIdentifier("parakeetRemovedFallback")
                    }
                    Text(SettingsPhase2Copy.keepTranscript)
                }
            }
            .listRowBackground(Color.card)
            .listRowSeparatorTint(Color.line)
            Section {
                Toggle(SettingsPhase2Copy.rightAway, isOn: $settings.autoTranscribe)
                    .toggleStyle(InkSwitchStyle(switchLabel: SettingsPhase2Copy.rightAway))
                    .accessibilityIdentifier("autoTranscribeToggle")
            } header: { Text(SettingsPhase2Copy.afterRecording).padding(.top, 24) } footer: { Text(SettingsPhase2Copy.rightAwaySubtitle) }
            .listRowBackground(Color.card)
            .listRowSeparatorTint(Color.line)
            Section {
                Button { router.push(.modelGuide) } label: {
                    SettingsAnswerRow(title: ModelGuideCopy.entry, answer: "")
                }
                .accessibilityIdentifier("modelGuideRow")
            } header: { Text(SettingsPhase2Copy.goingOnline).padding(.top, 24) } footer: { Text(SettingsPhase2Copy.online) }
            .listRowBackground(Color.card)
            .listRowSeparatorTint(Color.line)
            if let store = ports.speechModels, store.promotionVisible {
                Section { ParakeetSuggestionView(store: store, placement: .settings) }
                    .listRowBackground(Color.card)
                    .listRowSeparatorTint(Color.line)
            }
            SettingsNoticesSection()
        }
    }

    private var speakers: some View {
        @Bindable var settings = settings
        return Group {
            Section {
                Toggle(isOn: Binding(get: { settings.identifySpeakers }, set: { value in
                    settings.identifySpeakers = value
                    if value { model.openModel(.speakers, fromSwitch: true) }
                })) { description(SettingsPhase2Copy.tellApart, SettingsPhase2Copy.tellApartDescription) }
                    .toggleStyle(InkSwitchStyle(switchLabel: SettingsPhase2Copy.tellApart, topAligned: true))
                    .accessibilityIdentifier("identifySpeakersToggle")
                Toggle(isOn: Binding(get: { settings.recogniseSavedVoices }, set: { value in
                    settings.recogniseSavedVoices = value
                    if value { model.openModel(.voices, fromSwitch: true) }
                })) { description(SettingsPhase2Copy.recognise, SettingsPhase2Copy.recogniseDescription) }
                    .toggleStyle(InkSwitchStyle(switchLabel: SettingsPhase2Copy.recognise, topAligned: true))
                    .accessibilityIdentifier("recogniseSavedVoicesToggle")
            } header: { Text(SettingsPhase2Copy.whoIsSpeaking) } footer: {
                Text(pad ? SettingsPhase2Copy.runsOnIpad : SettingsPhase2Copy.runsOnIphone)
            }
            .listRowBackground(Color.card)
            .listRowSeparatorTint(Color.line)
            Section {
                Toggle(isOn: Binding(get: { settings.rememberPeopleIName }, set: settings.setRememberPeopleIName)) {
                    description(SettingsPhase2Copy.rememberDefault, SettingsPhase2Copy.rememberDefaultSubtitle)
                }
                .toggleStyle(InkSwitchStyle(switchLabel: SettingsPhase2Copy.rememberDefault, topAligned: true))
                .accessibilityIdentifier("rememberPeopleToggle")
                Toggle(isOn: $settings.automaticallyNameVoices) {
                    description(SettingsPhase2Copy.autoName, SettingsPhase2Copy.autoNameSubtitle)
                }
                .toggleStyle(InkSwitchStyle(switchLabel: SettingsPhase2Copy.autoName, topAligned: true))
                .accessibilityIdentifier("autoNameVoicesToggle")
                voicesRow
            } header: { Text(SettingsPhase2Copy.savedVoices) } footer: { Text(Wave6Copy.savedVoicesPrivacyPhone) }
            .listRowBackground(Color.card)
            .listRowSeparatorTint(Color.line)
            // Preserve installation status and size in the second layer, including retries and pending consent.
            Section {
                ForEach(model.models.filter { $0.part != .speech }) { row in
                    ModelRowView(row: row,
                                 onRemove: model.canRemove(row.part) ? { model.requestRemoveModel(row.part) } : nil) {
                        model.openModel(row.part)
                    }
                }
                if let semantic = ports.semanticSearchModels {
                    SemanticSearchModelRowView(store: semantic) {
                        pendingSemanticRemoval = true
                    }
                }
                if let localLLM = ports.localLLMModels {
                    LocalLLMModelRowView(store: localLLM) {
                        pendingLocalLLMRemoval = true
                    }
                }
                if let summaryModel = ports.summaryModels {
                    LocalLLMModelRowView(
                        store: summaryModel,
                        title: SummaryCopy.title,
                        subtitle: summaryModel.model.id,
                        idPrefix: "summaryModel"
                    ) {
                        pendingSummaryModelRemoval = true
                    }
                }
            }
            .listRowBackground(Color.card)
            .listRowSeparatorTint(Color.line)
            SettingsNoticesSection()
        }
    }

    private var about: some View {
        Group {
            Section {
                VStack(spacing: 8) {
                    PineconeMark(size: 64)
                    Text(verbatim: ProductName.full).font(.title2.weight(.semibold))
                    Text(SettingsPhase2Copy.version.replacingOccurrences(of: "{version}", with: model.version)).foregroundStyle(Color.muted)
                    Text(pad ? SettingsPhase2Copy.taglineIpad : SettingsPhase2Copy.taglineIphone)
                        .multilineTextAlignment(.center).padding(.top, 8)
                }.frame(maxWidth: .infinity).padding(.vertical, 20)
            }.listRowBackground(Color.canvasClear)
            Section {
                Link(destination: helpURL) {
                    SettingsRowLabel(title: SettingsPhase2Copy.help, subtitle: SettingsPhase2Copy.helpSubtitle)
                }.accessibilityIdentifier("aboutHelp")
                Link(destination: reportProblemURL) {
                    SettingsRowLabel(title: SettingsPhase2Copy.reportProblem, subtitle: SettingsPhase2Copy.reportProblemSubtitle)
                }.accessibilityIdentifier("aboutReportProblem")
                Button { router.push(.licenseText(.privacy)) } label: {
                    SettingsRowLabel(title: SettingsPhase2Copy.privacy, subtitle: pad ? SettingsPhase2Copy.privacyIpad : SettingsPhase2Copy.privacyIphone)
                }.accessibilityIdentifier("aboutPrivacy")
                Button(action: model.openLicenses) {
                    SettingsRowLabel(title: SettingsPhase2Copy.licences, subtitle: SettingsPhase2Copy.licencesSubtitle)
                }.accessibilityIdentifier("aboutLicences")
                Link(destination: sourceCodeURL) {
                    SettingsRowLabel(title: SettingsPhase2Copy.sourceCode, subtitle: sourceCodeURL.absoluteString.replacingOccurrences(of: "https://", with: ""))
                }.accessibilityIdentifier("aboutSourceCode")
            } footer: { Text(SettingsPhase2Copy.licenceLine.replacingOccurrences(of: "{year}",
                with: String(Calendar(identifier: .gregorian).component(.year, from: Date())))) }
            .listRowBackground(Color.card)
            .listRowSeparatorTint(Color.line)
        }
    }

    private var voicesRow: some View {
        Button(action: model.openVoices) {
            SettingsAnswerRow(title: SettingsPhase2Copy.savedVoices, answer: SettingsPhase2Copy.peopleCount(model.voices), icon: "person.crop.circle")
        }.accessibilityIdentifier("savedVoicesRow")
    }

    private func topic(_ title: String, answer: String, icon: String, page: SettingsPage, id: String) -> some View {
        Button { router.push(.settingsPage(page)) } label: {
            SettingsAnswerRow(title: title, answer: answer, icon: icon)
        }.accessibilityIdentifier(id)
    }

    private func description(_ title: String, _ subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
            Text(subtitle).font(.subheadline).foregroundStyle(Color.muted)
        }
    }
}

// MARK: - Subviews

private struct SettingsAnswerRow: View {
    static let iconSize: CGFloat = 30

    let title: String
    let answer: String
    var icon: String? = nil
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: 12) {
            if let icon {
                Image(systemName: icon).font(.body).foregroundStyle(Color.accentInk)
                    .frame(width: Self.iconSize, height: Self.iconSize).background(Color.accentTint, in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
            }
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).foregroundStyle(Color.ink)
                    if !answer.isEmpty { Text(answer).foregroundStyle(Color.muted) }
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            } else {
                Text(title).foregroundStyle(Color.ink)
                Spacer(minLength: 8)
                if !answer.isEmpty { Text(answer).foregroundStyle(Color.muted).multilineTextAlignment(.trailing) }
            }
            Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle()).accessibilityElement(children: .combine)
    }
}

private struct SpeechChoicesView: View {
    let store: SpeechModelsStore
    let rows: [ModelRow]
    let canRemoveParakeet: Bool
    let onRemoveParakeet: () -> Void
    let canRemoveCohere: Bool
    let onRemoveCohere: () -> Void
    let cohereFailed: Bool
    let onCancelCohere: () -> Void
    @Environment(\.locale) private var locale
    @Environment(Router.self) private var router

    var body: some View {
        if store.cohereCapable {
            if canRemoveCohere {
                cohereChoice
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(SettingsPhase2Copy.removeModel, action: onRemoveCohere)
                            .tint(Color.muted)
                    }
                    .contextMenu {
                        Button(SettingsPhase2Copy.removeModel, action: onRemoveCohere)
                    }
            } else {
                cohereChoice
            }
            Text(CohereNanoCopy.tradeoffNote)
                .font(.footnote)
                .foregroundStyle(Color.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 4)
                .accessibilityIdentifier("cohereNanoTradeoffNote")
        }
        if store.parakeetCapable {
            if canRemoveParakeet {
                choice(.parakeet, title: SettingsPhase2Copy.parakeet, subtitle: SettingsPhase2Copy.parakeetDescription)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(SettingsPhase2Copy.removeModel, action: onRemoveParakeet)
                            .tint(Color.muted)
                    }
                    .contextMenu {
                        Button(SettingsPhase2Copy.removeModel, action: onRemoveParakeet)
                    }
            } else {
                choice(.parakeet, title: SettingsPhase2Copy.parakeet, subtitle: SettingsPhase2Copy.parakeetDescription)
            }
        }
    }

    private var cohereChoice: some View {
        let installed = store.cohereInstallation == .verified
        let action = SpeechModelRowAction.cohereNano(installation: store.cohereInstallation, runnable: store.cohereRunnable)
        let status = cohereRowStatus
        return HStack(alignment: .top, spacing: 12) {
            Button {
                switch action {
                case .choose: store.choose(.cohereNano)
                case .verify: store.refreshCohere()
                case .download: router.push(.modelDownload(noteID: nil, part: nil))
                case .none: break
                }
            } label: {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: store.displayRecognizer == .cohereNano ? "checkmark.circle.fill" : "circle")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(store.displayRecognizer == .cohereNano ? Color.onAccent : Color.muted, Color.accent)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(CohereNanoCopy.name).foregroundStyle(Color.ink)
                        Text(CohereNanoCopy.descriptionShort).font(.subheadline).foregroundStyle(Color.muted)
                        if installed {
                            if let detail = ModelSize.precision(ModelCatalog.cohereNanoPrecision,
                                                                bytes: ModelCatalog.cohereNanoBytes).label(locale: locale) {
                                Text(detail).font(.caption).foregroundStyle(Color.muted)
                                    .accessibilityIdentifier("installedCohereNanoSize")
                            }
                            Text(ModelRowStatus.ready.label).font(.caption).foregroundStyle(Color.muted)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.buttonStyle(.plain).disabled(action == .none)
                .accessibilityIdentifier("chooseCohereNano")
                .accessibilityAddTraits(store.displayRecognizer == .cohereNano ? [.isSelected] : [])
            if canRemoveCohere {
                Menu {
                    Button(SettingsPhase2Copy.removeModel, action: onRemoveCohere)
                        .accessibilityIdentifier("removeModelAction-cohereNano")
                } label: {
                    Image(systemName: "ellipsis")
                        .foregroundStyle(Color.muted)
                        .frame(width: HitTarget.minimum, height: HitTarget.minimum)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(SettingsPhase2Copy.removeModel)
                .accessibilityIdentifier("removeModelOptions-cohereNano")
            }
            if !installed {
                VStack(spacing: 4) {
                    if action == .download {
                        Button(SettingsPhase2Copy.download) { router.push(.modelDownload(noteID: nil, part: nil)) }
                            .buttonStyle(.bordered).buttonBorderShape(.capsule)
                            .accessibilityIdentifier("downloadCohereNano")
                    } else if case .downloading = store.cohereInstallState {
                        Button(Wave6Copy.commonCancel) { onCancelCohere() }
                            .buttonStyle(.bordered).buttonBorderShape(.capsule)
                            .accessibilityIdentifier("cancelCohereNano")
                    }
                    Text(SizeCopy.transfer(.init(bytes: ModelCatalog.cohereNanoBytes), locale: locale)).font(.caption).foregroundStyle(Color.muted)
                    if let status, status != .notDownloaded {
                        Text(status.label).font(.caption).foregroundStyle(status.tone.color)
                    }
                }
            }
        }.padding(.vertical, 6)
    }

    private var cohereRowStatus: ModelRowStatus? {
        switch store.cohereInstallState {
        case .downloading(let percent): return .downloading(percent: percent)
        case .verifying: return .checking
        case .failed: return .failed
        case .idle:
            switch store.cohereInstallation {
            case .verified: return .ready
            case .checking: return .checking
            case .installing: return .downloading(percent: 0)
            case .unavailable: return .failed
            case .missing: return cohereFailed ? .failed : .notDownloaded
            }
        }
    }

    private func choice(_ recognizer: SpeechRecognizer, title: String, subtitle: String) -> some View {
        let installed = recognizer == .whistle || store.installation == .verified
        let row = rows.first { $0.part == .speech }
        let action: SpeechModelRowAction = recognizer == .whistle ? .choose
            : .parakeet(installation: store.installation, status: (store.cohereCapable && store.installation == .missing && row?.status == .pending) ? .notDownloaded : row?.status, runnable: store.canChooseParakeet)
        return HStack(alignment: .top, spacing: 12) {
            Button {
                switch action {
                case .choose: store.choose(recognizer)
                case .verify: store.refresh()
                case .download: router.push(.parakeetDownload)
                case .none: break
                }
            } label: {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: store.displayRecognizer == recognizer ? "checkmark.circle.fill" : "circle")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(store.displayRecognizer == recognizer ? Color.onAccent : Color.muted, Color.accent)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).foregroundStyle(Color.ink)
                        Text(subtitle).font(.subheadline).foregroundStyle(Color.muted)
                        if recognizer == .parakeet, installed {
                            if let detail = ModelSize.precision(ModelCatalog.parakeetPrecision, bytes: ModelCatalog.parakeetBytes).label(locale: locale) {
                                Text(detail).font(.caption).foregroundStyle(Color.muted)
                                    .accessibilityIdentifier("installedParakeetSize")
                            }
                            Text(ModelRowStatus.ready.label).font(.caption).foregroundStyle(Color.muted)
                        }
                    }
                    if recognizer == .whistle {
                        Spacer(minLength: 8)
                        Text(SettingsPhase2Copy.builtIn).font(.subheadline).foregroundStyle(Color.muted)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.buttonStyle(.plain).disabled(action == .none)
                .accessibilityIdentifier(recognizer == .whistle ? "chooseWhistle" : "chooseParakeet")
                .accessibilityAddTraits(store.displayRecognizer == recognizer ? [.isSelected] : [])
            if recognizer == .parakeet, canRemoveParakeet {
                Menu {
                    Button(SettingsPhase2Copy.removeModel, action: onRemoveParakeet)
                        .accessibilityIdentifier("removeModelAction-speech")
                } label: {
                    Image(systemName: "ellipsis")
                        .foregroundStyle(Color.muted)
                        .frame(width: HitTarget.minimum, height: HitTarget.minimum)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(SettingsPhase2Copy.removeModel)
                .accessibilityIdentifier("removeModelOptions-speech")
            }
            if recognizer == .parakeet, !installed {
                VStack(spacing: 4) {
                    if action == .download {
                        Button(SettingsPhase2Copy.download) { router.push(.parakeetDownload) }
                            .buttonStyle(.bordered).buttonBorderShape(.capsule)
                            .accessibilityIdentifier("downloadParakeet")
                    }
                    Text(SizeCopy.transfer(.init(bytes: ModelDownloadPlan.fullDownloadBytes(.speech, recognizer: .parakeet)), locale: locale)).font(.caption).foregroundStyle(Color.muted)
                    if let row = rows.first(where: { $0.part == .speech }), row.status != .notDownloaded {
                        Text(row.status.label).font(.caption).foregroundStyle(row.status.tone.color)
                    }
                }
            }
        }.padding(.vertical, 6)
    }
}

private struct SemanticSearchModelRowView: View {
    let store: SemanticSearchModelStore
    let onRemove: () -> Void
    @Environment(\.locale) private var locale

    var body: some View {
        let row = HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(SemanticSearchCopy.name)
                    .foregroundStyle(Color.ink)
                Text(SemanticSearchCopy.descriptionShort)
                    .font(.subheadline)
                    .foregroundStyle(Color.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Text(SizeCopy.text(
                    store.isInstalled ? ModelCatalog.semanticSearchInstalledBytes : ModelCatalog.semanticSearchBytes,
                    locale: locale
                ))
                .font(.caption)
                .foregroundStyle(Color.muted)
                .accessibilityIdentifier("semanticSearchModelSize")
                if store.isInstalled {
                    Text(ModelRowStatus.ready.label)
                        .font(.caption)
                        .foregroundStyle(ModelRowStatus.ready.tone.color)
                        .accessibilityIdentifier("semanticSearchModelStatus")
                } else if store.isDownloading || store.isVerifying {
                    Text(store.rowStatus.label)
                        .font(.caption)
                        .foregroundStyle(store.rowStatus.tone.color)
                        .accessibilityIdentifier("semanticSearchModelStatus")
                }
                if let error = store.errorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(Tone.error.color)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("semanticSearchModelError")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if store.canRemove {
                Menu {
                    Button(SettingsPhase2Copy.removeModel, action: onRemove)
                        .accessibilityIdentifier("removeModelAction-semanticSearch")
                } label: {
                    Image(systemName: "ellipsis")
                        .foregroundStyle(Color.muted)
                        .frame(width: HitTarget.minimum, height: HitTarget.minimum)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(SettingsPhase2Copy.removeModel)
                .accessibilityIdentifier("removeModelOptions-semanticSearch")
            } else if store.canCancel {
                Button(Wave6Copy.commonCancel) { store.cancelDownload() }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .accessibilityIdentifier("cancelSemanticSearch")
            } else if store.canDownload {
                Button(SettingsPhase2Copy.download) { store.download() }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .accessibilityIdentifier("downloadSemanticSearch")
            }
        }
        .padding(.vertical, 6)

        if store.canRemove {
            row
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(SettingsPhase2Copy.removeModel, action: onRemove)
                        .tint(Color.muted)
                }
                .contextMenu {
                    Button(SettingsPhase2Copy.removeModel, action: onRemove)
                }
        } else {
            row
        }
    }
}

/// A row that opens a screen: its title, a subtitle and a chevron.
struct SettingsRowLabel: View {
    let title: String
    let subtitle: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(Color.ink)
                Text(subtitle).font(.subheadline).foregroundStyle(Color.muted)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.forward").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

private struct SettingsNoticesSection: View {
    @Environment(NoticesStore.self) private var notices
    var body: some View {
        let banners = notices.settingsBanners
        if !banners.isEmpty {
            Section {
                BannerList(specs: banners, onAction: { spec, action in notices.perform(action, on: spec) },
                           onDismiss: notices.dismiss)
            }
            .listRowInsets(EdgeInsets()).listRowBackground(Color.canvasClear)
        }
    }
}

private struct SpeechLanguagePicker: View {
    let model: SettingsModel
    @Binding var language: String
    @Environment(\.locale) private var locale
    var body: some View {
        Picker(selection: $language) {
            ForEach(model.languageOptions(chosen: language, name: name(of:)), id: \.id) { option in
                Group {
                    if option.installed {
                        Text("\(name(of: option.id)) · Installed", tableName: "Settings")
                    } else {
                        Text(name(of: option.id))
                    }
                }.tag(option.id)
            }
        } label: {
            Text("Speech language", tableName: "Settings")
        }
        // A list of its own rather than a menu: a long language name wraps instead of being cut at large text sizes.
        .pickerStyle(.navigationLink)
        .accessibilityIdentifier("speechLanguagePicker")
    }

    private func name(of identifier: String) -> String { locale.localizedString(forIdentifier: identifier) ?? identifier }
}

enum AppLanguageSection {
    nonisolated static func name(of code: String) -> String {
        Locale(identifier: code).localizedString(forIdentifier: code)?.localizedCapitalized ?? code
    }
}
