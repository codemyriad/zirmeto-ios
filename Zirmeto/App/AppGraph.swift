import Dispatch
import SwiftUI
import Synchronization
import ZirmetoEngine
import ZirmetoInference
import ZirmetoNotebook
import ZirmetoSherpa
import ZirmetoWhistle

/// The stores of one app run, built from an `AppEnvironment`, and the launch work that makes them ready.
@MainActor final class AppGraph {
    let environment: AppEnvironment
    let startup = Startup()
    let router = Router()
    let errors = ErrorPresenter()
    let settings: SettingsStore
    let backup: BackupModel
    let voiceEnrollment: VoiceEnrollmentAdapter
    let noticeCenter: NoticeCenter
    let notices: NoticesStore
    let library: LibraryStore
    let voices: VoicesStore
    let playback: PlaybackStore
    let processing: ProcessingStore
    let recording: RecordingStore
    let precomputer: (any RecordingPrecomputing)?
    let semanticSearch: SemanticSearchService?
    /// Refines drafted titles when an optional local model is installed (`AppEnvironment.titleModels`).
    let titles: TitleRefinementService?
    let summaryService: MeetingSummaryService?
    let summaryStore: MeetingSummaryStore
    private let appActiveFlag = AppActiveFlag()
    private let memoryWarningFlag = MemoryWarningState()
    let imports: ImportStore
    let trash: TrashService
    let exports: ExportStore
    /// Refines generated titles with Apple's on-device model; nil where iOS has none.
    let appleTitles: AppleTitles?
    /// What the Settings screen reads.
    let settingsPorts: SettingsAdapter
    let libraryScreen: LibraryScreenModel
    /// Midnight or a DST change while Zirmeto is open redraws the Library (activation covers a day that changed
    /// while it was away, in `becameActive()`).
    private let timeChangeObserver: NotificationObserver
    /// Wakes a pressure-paused recording-time precomputer immediately when thermal state or Low Power Mode clears.
    private let thermalObserver: NotificationObserver
    private let powerStateObserver: NotificationObserver
    private let memoryWarningObserver: NotificationObserver
    private let memoryRecoveryObserver: any DispatchSourceMemoryPressure
    /// Builds each Note screen's model.
    let noteScreens: NoteScreens
    /// Set once `start()` has returned to the app.
    let launchFinished = LaunchFinished()

    init(environment: AppEnvironment) {
        self.environment = environment
        settings = SettingsStore(defaults: environment.defaults, clock: environment.clock,
                                 defaultLanguage: environment.locale.identifier(.bcp47))
        #if DEBUG
        if environment.suppressVoicesQuestion { settings.answerVoiceSetup(enable: nil) }
        #endif
        noticeCenter = NoticeCenter(settings: settings, notifier: environment.notifier) { [settings, transcriber = environment.transcriber] in
            // The shared notice rule must not offer an impossible download. This never records consent.
            let status = await transcriber.assetStatus(locale: Locale(identifier: settings.speechLanguage))
            return status == .ready || status == .unsupported
        }
        library = LibraryStore(root: environment.root, errors: errors)
        backup = BackupModel(settings: settings, root: environment.root, library: library)
        voices = VoicesStore(library: library, settings: settings, clock: environment.clock)
        voices.printsReady = { [analyzer = environment.analyzer] in await analyzer.printsReady() }
        let audioLeases = AudioSourceLeases()
        playback = PlaybackStore(playback: environment.playback, library: library, audioLeases: audioLeases, preview: { note, position in
            var note = note
            note.playbackPosition = position
            return note.transcriptPreview?.display
        })
        let activeFlag = appActiveFlag
        let settingsStore = settings
        let drafts = library.noteStore.map { DraftNamesStore(notes: $0) }
        let liveTranscript = RecordingLiveTranscript(drafts: drafts)
        let liveVoices = voices.liveVoices
        let warningFlag = memoryWarningFlag
        let pressure = SemanticIndexPressure(
            thermalState: { ProcessInfo.processInfo.thermalState },
            availableMemory: TranscriptionJob.availableMemory,
            physicalMemory: { ProcessInfo.processInfo.physicalMemory },
            isMemoryWarningActive: { warningFlag.pausesIndexing },
            isBackgrounded: { !activeFlag.isActive }
        )
        let semanticSearch: SemanticSearchService? = (try? SemanticSearchCache(libraryRoot: environment.root)).map { cache in
            SemanticSearchService(
                cache: cache,
                // The Library offers its notes for indexing before the model's check ends (`checkOptionalModels`).
                embedder: OnnxEmbeddingProvider(modelsRoot: environment.models, isVerified: { [root = environment.models] in
                    $0 == ModelCatalog.semanticSearch.sourceSha256
                        && ModelVerifier.shared.isChecked(ModelCatalog.semanticSearch, in: root)
                }),
                pressure: pressure
            )
        }
        self.semanticSearch = semanticSearch
        let recordingFlag = ActivityFlag(), savedWork = ActivityFlag()
        let titles = library.noteStore.map { notes in
            TitleRefinementService(notes: notes, models: environment.titleModels, isSuspended: {
                recordingFlag.isActive || pressure.suspendReason(preempted: false) != nil
            })
        }
        self.titles = titles
        @MainActor final class SummaryStoreRef { weak var value: MeetingSummaryStore? }
        let summaryStoreRef = SummaryStoreRef()
        let hardwareProbe = IOSLocalLLMHardwareProbe(storage: environment.storage, storageURL: environment.models)
        let summaryLoader = environment.summaryBackendLoader ?? { _ in
            throw SummaryBackendProviderError.runtimeUnavailable
        }
        let summaryService: MeetingSummaryService? = library.noteStore.map { notes in
            MeetingSummaryService(
                notes: notes,
                hardware: { await hardwareProbe.probe() },
                loadBackend: summaryLoader,
                isSuspended: {
                    recordingFlag.isActive || pressure.suspendReason(preempted: false) != nil
                },
                clock: environment.clock,
                onStateChange: { noteID, state in
                    Task { @MainActor in
                        summaryStoreRef.value?.updateState(state, for: noteID)
                    }
                }
            )
        }
        self.summaryService = summaryService
        let summaryStore = MeetingSummaryStore(service: summaryService)
        summaryStoreRef.value = summaryStore
        self.summaryStore = summaryStore
        // Audio work waits until every optional model is out of memory.
        let beginAudioWork: @Sendable () async -> Void = {
            await semanticSearch?.beginPreemption()
            await titles?.beginPreemption()
            await summaryService?.beginPreemption()
        }
        let endAudioWork: @Sendable () async -> Void = {
            await semanticSearch?.endPreemption()
            await titles?.endPreemption()
            await summaryService?.endPreemption()
        }
        let precomputer: (any RecordingPrecomputing)? = library.noteStore.map { notes in
            let checkpoints = CheckpointFiles(notes: notes)
            let modelsRoot = environment.models
            let speechModels = environment.speechModels
            let transcriber = environment.transcriber
            let analyzer = environment.analyzer
            return CAFPrefixPrecomputer(
                checkpoints: checkpoints,
                budget: .shared,
                mode: { settingsStore.currentTranscriptionMode },
                engine: {
                    switch transcriber.recognizer {
                    case .parakeet:
                        guard SherpaRuntime.isLinked else { return .none }
                        return .parakeet(.init(
                            models: ParakeetTranscriber.Models(root: modelsRoot),
                            runtime: SherpaRuntime.speech,
                            speakerEngines: { await analyzer.streamingEngines() },
                            identifySpeakers: { settingsStore.currentIdentifySpeakers },
                            printsReady: { await analyzer.printsReady() },
                            drafts: drafts,
                            liveVoices: {
                                settingsStore.allowsSavedVoiceRecognition
                                    ? liveVoices.voices(generation: settingsStore.currentVoicesGeneration)
                                    : []
                            },
                            automaticallyNameVoices: { settingsStore.currentAutomaticallyNameVoices }
                        ))
                    case .whistle:
                        guard let speechModels else { return .none }
                        return .whistle(.init(acceptance: { speechModels.whistleCapability }))
                    case .cohereNano:
                        guard speechModels?.cohereCapable == true,
                              let selected = try? transcriber.forJob(recognizer: SpeechRecognizer.cohereNano.rawValue),
                              let cohere = selected as? CohereTranscriber else { return .none }
                        return .cohere(cohere)
                    case .appleSpeech:
                        return .none
                    }
                },
                pressure: PrecomputePressure(isAppActive: { activeFlag.isActive },
                                             hasForegroundSavedJob: { savedWork.isActive },
                                             isMemoryWarningActive: { warningFlag.isActive }),
                recordingSpeakers: {
                    guard settingsStore.currentIdentifySpeakers else { return nil }
                    return await analyzer.recordingEngines()
                },
                onLiveWords: { noteID, words, recognizer in
                    Task { @MainActor in
                        guard liveTranscript.noteID == noteID else { return }
                        liveTranscript.update(noteID: noteID, words: words, recognizer: recognizer)
                    }
                },
                onPressureStateChanged: { noteID, reason in
                    Task { @MainActor in
                        liveTranscript.setPausedForPressure(reason != nil, for: noteID)
                    }
                },
                onBeginAudioWork: beginAudioWork,
                onEndAudioWork: endAudioWork
            )
        }
        self.precomputer = precomputer
        processing = Self.processing(environment: environment, library: library, voices: voices, settings: settings,
                                     notices: noticeCenter, drafts: drafts, precomputer: precomputer,
                                     audioLeases: audioLeases,
                                     isAudioInUse: { [weak playback] id in
                                         playback?.controls.noteID == id
                                     },
                                     beginAudioWork: beginAudioWork, endAudioWork: endAudioWork)
        recording = RecordingStore(.init(environment: environment, library: library, processing: processing,
                                         playback: playback, settings: settings, notices: noticeCenter, router: router,
                                         ready: { [startup] in _ = await startup.ready() }, precompute: precomputer,
                                         liveTranscript: liveTranscript))
        processing.coordinator?.onRecordingWorkBlocked = { [weak recording, precomputer] blocked in
            savedWork.set(blocked)
            precomputer?.wake()
            if !blocked { recording?.controller.resumeRecordingWorkIfActive() }
        }
        recording.controller.observe { state in
            guard recordingFlag.isActive != state.inProgress else { return }
            recordingFlag.set(state.inProgress)
            Task {
                await titles?.conditionsChanged()
                await summaryService?.conditionsChanged()
            }
        }
        #if DEBUG
        if environment.launch.seed == .recording, environment.draftClock != nil {
            recording.controller.observe { [weak recording] state in
                guard case .active(let active) = state, let recording,
                      recording.screen.liveTranscript.isEmpty else { return }
                recording.screen.liveTranscript.update(noteID: active.noteID, words: TestFixtures.growingLiveWords)
            }
        }
        #endif
        voiceEnrollment = VoiceEnrollmentAdapter(makeCapture: { AVCaptureAdapter() }, analyzer: environment.analyzer,
            settings: settings, playback: playback, recording: recording,
            root: environment.exports.appendingPathComponent("VoiceEnrollment"),
            onBeginAudioWork: beginAudioWork, onEndAudioWork: endAudioWork)
        let importFiles = CoordinatedFileImporter(storage: environment.storage)
        let importService = library.noteStore.map {
            ImportService(notes: $0, files: importFiles, audio: environment.audio,
                          storage: environment.storage, clock: environment.clock)
        }
        imports = ImportStore(service: importService, library: library, processing: processing, settings: settings,
                              router: router, clock: environment.clock, files: importFiles,
                              scratch: environment.exports.appendingPathComponent("Imports")) { [startup] in _ = await startup.ready() }
        trash = TrashService(.init(
            notes: library, queue: processing, voices: voices,
            host: AppTrashHost(recording: recording, playback: playback, router: router, settings: settings),
            undo: TrashUndo(), clock: environment.clock, calendar: environment.calendar))
        exports = ExportStore(library: library, audio: environment.audio,
                              folder: environment.exports,
                              texts: ExportCopy.texts(locale: environment.locale, timeZone: environment.timeZone),
                              audioLeases: audioLeases,
                              audioReady: { [recording] in await recording.controller.settle() }) { [startup] in
            _ = await startup.ready()
        }
        #if DEBUG
        if environment.holdArchiveExport { exports.archiveFixture = ArchiveExportFixture(folder: environment.exports) }
        #endif
        libraryScreen = Self.libraryScreen(environment: environment, library: library, processing: processing,
                                           recording: recording, trash: trash, semanticSearch: semanticSearch)
        libraryScreen.connect(router: router, recording: recording, errors: errors)
        timeChangeObserver = NotificationObserver(center: environment.timeChanges,
                                                  name: UIApplication.significantTimeChangeNotification) { [weak libraryScreen] in
            libraryScreen?.clockChanged()
        }
        thermalObserver = NotificationObserver(center: .default,
                                               name: ProcessInfo.thermalStateDidChangeNotification) { [precomputer, semanticSearch] in
            precomputer?.wake()
            if let semanticSearch { Task { await semanticSearch.pressureChanged() } }
            Task {
                await titles?.conditionsChanged()
                await summaryService?.conditionsChanged()
            }
        }
        powerStateObserver = NotificationObserver(center: .default,
                                                  name: Notification.Name.NSProcessInfoPowerStateDidChange) { [precomputer] in
            precomputer?.wake()
        }
        memoryWarningObserver = NotificationObserver(center: .default,
                                                     name: UIApplication.didReceiveMemoryWarningNotification) { [warningFlag, semanticSearch, precomputer] in
            warningFlag.receivedWarning()
            precomputer?.wake()
            if let semanticSearch { Task { await semanticSearch.pressureChanged() } }
            Task {
                await titles?.conditionsChanged()
                await summaryService?.conditionsChanged()
            }
        }
        // The app can stay on screen for the whole call. A recovery signal only wakes the live
        // recorder to recheck memory, power, temperature and any saved job ahead of it.
        let recovery = DispatchSource.makeMemoryPressureSource(eventMask: .normal, queue: .main)
        recovery.setEventHandler { [warningFlag, precomputer] in
            if warningFlag.pressureReturnedToNormal() { precomputer?.wake() }
        }
        recovery.activate()
        memoryRecoveryObserver = recovery
        noteScreens = Self.noteScreens(library: library, voices: voices, processing: processing, playback: playback,
                                       recording: recording, exports: exports, trash: trash, router: router, errors: errors,
                                       settings: settings)
        processing.modelDownload = ModelDownloadAdapter(
            settings: settings, processing: processing, transcriber: environment.transcriber,
            analyzer: environment.analyzer, storage: environment.storage, notices: noticeCenter,
            root: environment.root, models: environment.models, platform: environment.platform,
            downloadTranscriber: environment.downloadTranscriber)
        if let semanticSearch, let semanticModels = environment.semanticSearchModels {
            semanticModels.onModelReady = { [semanticSearch] in
                await semanticSearch.modelAvailabilityChanged()
            }
            semanticModels.onBeforeRemove = { [semanticSearch] in
                await semanticSearch.beginPreemption()
            }
            semanticModels.onAfterRemove = { [semanticSearch] succeeded in
                if succeeded {
                    await semanticSearch.modelRemoved()
                }
                await semanticSearch.endPreemption()
            }
        }
        if let localLLMModels = environment.localLLMModels {
            localLLMModels.onModelReady = { [titles] in
                await titles?.conditionsChanged()
            }
            localLLMModels.onBeforeRemove = { [titles] in
                await titles?.beginPreemption()
            }
            localLLMModels.onAfterRemove = { [titles] _ in
                await titles?.endPreemption()
            }
        }
        if let summaryModels = environment.summaryModels {
            summaryModels.onBeforeRemove = { [summaryService] in
                await summaryService?.beginPreemption()
            }
            summaryModels.onAfterRemove = { [summaryService] _ in
                await summaryService?.endPreemption()
            }
        }
        processing.summaries = summaryStore
        if let speechModels = environment.speechModels {
            if speechModels.parakeetCapable {
                processing.parakeetDownload = ModelDownloadAdapter(settings: settings, processing: processing,
                    transcriber: environment.transcriber, analyzer: environment.analyzer, storage: environment.storage,
                    notices: noticeCenter, root: environment.root, models: environment.models, platform: environment.platform,
                    downloadTranscriber: environment.parakeetDownloadTranscriber ?? environment.downloadTranscriber, speechOnly: true)
            }
            speechModels.onDownload = { [weak router] in router?.push(.parakeetDownload) }
            speechModels.onChange = { [weak processing, weak recording, weak speechModels, precomputer] in
                // Stop this generation synchronously. A later model change
                // cannot cancel the replacement in a delayed preemption task.
                precomputer?.suspend()
                if let speechModels { liveTranscript.selectRecognizer(speechModels.selectedRecognizer()) }
                recording?.controller.resumeRecordingWorkIfActive()
                Task { await processing?.models.refresh() }
            }
        }
        settingsPorts = SettingsAdapter(settings: settings, library: library, voices: voices, processing: processing,
                                        notices: noticeCenter, transcriber: environment.transcriber,
                                        platform: environment.platform, modelsRoot: environment.models,
                                        defaults: environment.defaults)
        appleTitles = AppleTitles(model: environment.appleTitleModel, notes: library.noteStore, processing: processing,
                                  recording: recording.controller) { [startup] in _ = await startup.ready() }
        notices = NoticesStore(center: noticeCenter, router: router, processing: processing, recording: recording)
        registerNotices()
        registerStartup()
    }

    /// Every source of the banners' facts, and what each does when its banner is closed.
    private func registerNotices() {
        noticeCenter.register({ [processing] in processing.contribute(to: &$0) },
                              dismiss: { [processing] in if $0.isDownloadFailure { processing.dismissInstallFailure() } })
        noticeCenter.register({ [recording] in recording.contribute(to: &$0) },
                              dismiss: { [recording] in recording.dismissNotice($0) })
        noticeCenter.register({ [imports] in imports.contribute(to: &$0) },
                              dismiss: { [imports] in imports.dismissNotice($0) })
        noticeCenter.register { [trash] in trash.contribute(to: &$0) }
        noticeCenter.register { [library, voices] facts in
            facts.unreadableNotes = library.unreadableCount
            facts.libraryUnavailable = library.loadFailure != nil
            // A damaged list is set aside and offers Forget everyone in Saved voices; newer or unreadable is told here.
            if library.loadFailure == nil, voices.isUnavailable { facts.voicesUnavailable = true }
        }
    }

    /// The transcription queue and the job it runs, over the library's notes. Without a library there is no queue.
    private static func processing(environment: AppEnvironment, library: LibraryStore, voices: VoicesStore,
                                   settings: SettingsStore, notices: NoticeCenter,
                                   drafts: DraftNamesStore?,
                                   precomputer: (any RecordingPrecomputing)? = nil,
                                   audioLeases: AudioSourceLeases? = nil,
                                   isAudioInUse: (@MainActor @Sendable (UUID) -> Bool)? = nil,
                                   beginAudioWork: @escaping @Sendable () async -> Void,
                                   endAudioWork: @escaping @Sendable () async -> Void) -> ProcessingStore {
        let progress = JobProgress(battery: UIDeviceBattery(), uptimeMs: environment.transcriptionUptimeMs,
                                   onFinalization: { [settings] in settings.recordFinalization($0) },
                                   onProcessingSpeed: { [settings] model, audioMs, elapsedMs in
                                       settings.recordProcessingSpeed(for: model, audioMs: audioMs, elapsedMs: elapsedMs)
                                   })
        let checkpoints: any CheckpointStoring = library.noteStore.map { CheckpointFiles(notes: $0) } ?? NoLibraryWork()
        voices.drafts = drafts
        settings.bindDraftNames(drafts)
        let preemptPrecompute: (@MainActor @Sendable () async -> Void)?
        if let precomputer {
            preemptPrecompute = { await precomputer.preempt() }
        } else {
            preemptPrecompute = nil
        }
        let coordinator = library.noteStore.map { notes in
            let job = TranscriptionJob(notes: notes, transcriber: environment.transcriber, analyzer: environment.analyzer,
                                       checkpoints: checkpoints, provenance: ProvenanceFiles(notes: notes),
                                       host: AppJobHost(settings: settings, voices: voices), clock: environment.clock,
                                       drafts: drafts, uptimeMs: environment.transcriptionUptimeMs, diagnostics: SpeechRunLog.diagnostics(base: environment.speechModels?.diagnostics(base: InternalWhistle.diagnostics) ?? InternalWhistle.diagnostics))
            let parts = TranscriptionCoordinator.Parts(
                jobs: JobStore(repository: JobRepository(root: environment.root)), notes: notes, runner: job,
                checkpoints: NoteWorkFolders(notes: notes, drafts: drafts),
                consent: .recorded(settings: settings, speech: environment.transcriber, speakers: environment.analyzer,
                                  parakeetReady: { [models = environment.models] in ModelCatalog.parakeet.ready(in: models) }),
                notifier: environment.notifier, background: environment.background, clock: environment.clock,
                backgroundTitle: { String(localized: "Transcribing “\($0)”", table: "Transcription",
                                          comment: "The system's progress while a note is transcribed") },
                backgroundSubtitle: String(localized: "Your audio stays on this device", table: "Transcription",
                                           comment: "Subtitle of the system's progress while a note is transcribed"),
                progress: progress, recognizer: environment.transcriber.recognizer.rawValue,
                recognizerChoice: { environment.transcriber.recognizer.rawValue },
                consentForRecognizer: { identity in
                    guard let speech = try? environment.transcriber.forJob(recognizer: identity) else {
                        return ModelConsent(unavailability: { _, _ in .model }) { _, _ in false }
                    }
                    return .recorded(settings: settings, speech: speech, speakers: environment.analyzer,
                        parakeetReady: { [models = environment.models] in ModelCatalog.parakeet.ready(in: models) },
                        cohereReady: { [models = environment.models] in ModelCatalog.cohereNano.ready(in: models) })
                },
                fallbackRecognizer: { job, _ in await SpeechFallback.recognizer(for: job, transcriber: environment.transcriber) },
                eventUptimeMs: environment.launch.marksLaunchFinished ? environment.transcriptionUptimeMs : nil,
                onPreemptPrecompute: preemptPrecompute,
                onBeginAudioWork: beginAudioWork,
                onEndAudioWork: endAudioWork,
                audio: environment.audio,
                audioLeases: audioLeases,
                isAudioInUse: isAudioInUse)
            return TranscriptionCoordinator(parts, settings: settings)
        }
        let models = ModelInstalls(transcriber: environment.downloadTranscriber ?? environment.transcriber, analyzer: environment.analyzer,
                                   clock: environment.clock, job: progress, availabilityTranscriber: environment.downloadTranscriber.map { _ in environment.transcriber }, background: environment.background,
                                   backgroundTitle: { String(localized: "Downloading models", table: "Processing") },
                                   backgroundSubtitle: {
                                       String(localized: "They run on this device", table: "Processing",
                                              comment: "Subtitle of the system's progress while models download")
                                   },
                                   language: { [settings] in settings.speechLanguage })
        let processing = ProcessingStore(coordinator: coordinator, progress: progress, checkpoints: checkpoints, models: models,
                                         analyzer: environment.analyzer, notices: notices, drafts: drafts)
        processing.speechModels = environment.speechModels
        processing.semanticSearchModels = environment.semanticSearchModels
        processing.localLLMModels = environment.localLLMModels
        processing.summaryModels = environment.summaryModels
        return processing
    }

    /// The Library over the notes, the queue and the recorder.
    private static func libraryScreen(environment: AppEnvironment, library: LibraryStore, processing: ProcessingStore,
                                      recording: RecordingStore, trash: TrashService,
                                      semanticSearch: SemanticSearchService? = nil) -> LibraryScreenModel {
        var ports = LibraryScreenModel.Ports(
            notes: { library.notes }, loading: { !library.isLoaded && library.loadFailure == nil },
            unavailable: { library.loadFailure != nil }, processing: { processing.state },
            phase: { processing.progress.phase(for: $0) }, install: { processing.models.download },
            recording: { recording.state }, finishing: { recording.finishingNoteID },
            transcribe: { await processing.transcribe($0, kind: $1, origin: .screen) },
            startOver: { await processing.startOver($0) },
            stop: { processing.stop($0) }, dequeue: { processing.dequeue($0) },
            update: { _ = library.update($0, $1) }, trash: { _ = await trash.requestTrash($0) },
            speakerModelsReady: { await processing.speakerModelsReady() },
            setRecordingTitle: { recording.controller.setTitle($0) },
            cloudBackup: {
                #if DEBUG
                if environment.launch.backupExcluded { return library.isLoaded ? false : nil }
                #endif
                return library.cloudBackup
            },
            semanticSearch: semanticSearch,
            clock: environment.clock, calendar: environment.calendar)
        ports.preserveFinishingTitle = { recording.controller.preserveFinishingRename($1, for: $0) }
        return LibraryScreenModel(ports: ports, defaults: environment.defaults)
    }

    /// Runs the launch steps once; the app is ready when it returns.
    @discardableResult func start() async -> StartupReport {
        let report = await startup.run()
        checkOptionalModels()
        #if ZIRMETO_INTERNAL_TESTFLIGHT
        if environment.launch.whistleLab, ProcessInfo.processInfo.arguments.contains("--internal-whistle-lab-soak") {
            Task { await InternalWhistle.runLabSoak() }
        }
        if environment.launch.whistleLab, library.notes.isEmpty,
           let fixture = Bundle.main.resourceURL?.appendingPathComponent("WhistleTests/jfk.wav"),
           FileManager.default.fileExists(atPath: fixture.path) {
            _ = await imports.importFile(fixture, opensNote: true).value
        }
        #endif
        // The models' status is read once the library is ready, without holding the launch for it.
        Task { [models = processing.models] in await models.refresh() }
        #if DEBUG
        if environment.launch.importingFixture { imports.prepareImportingFixture() }
        if environment.launch.failedImportFixture, imports.tracker.cards.isEmpty {
            let source = environment.root.appendingPathComponent("Damaged audio.ogg")
            if (try? Data("OggS damaged".utf8).write(to: source)) != nil {
                _ = await imports.importFile(source, opensNote: false).value
            }
        }
        if let seed = environment.launch.seed {
            TestFixtures.prepare(seed, settings: settings, processing: processing, voices: voices,
                                 draftSpeakerSuggestion: environment.launch.draftSpeakerSuggestion)
        }
        switch environment.launch.openFixture {
        case .note(let id): router.openNote(id)
        case .newest: if let id = library.notes.first?.id { router.openNote(id) }
        case nil: break
        }
        #endif
        return report
    }

    /// Opens what a notification tap or a link asks for, once the app is ready.
    func handle(_ link: DeepLink) {
        let handler = DeepLinkHandler(router: router, library: library, processing: processing, recording: recording,
                                      ready: { [startup] in _ = await startup.ready() })
        Task { await handler.handle(link) }
    }

    /// Zirmeto came back to the screen: the Library redraws if the local day changed meanwhile; the notification
    /// permission and the speech model may have changed in Settings,
    /// and on iOS 18 a transcription paused by the end of the background time resumes from its checkpoint
    /// (`EnqueueRules.resumesOnActivation`). The returned task ends once both are done.
    @discardableResult
    func becameActive() -> Task<Void, Never> {
        appActiveFlag.set(true)
        memoryWarningFlag.becameActive()
        appleTitles?.setOpen(true)
        precomputer?.wake()
        if let semanticSearch {
            let activeFlag = appActiveFlag
            Task {
                if activeFlag.isActive {
                    await semanticSearch.becameActive()
                } else {
                    await semanticSearch.enterBackground()
                }
            }
        }
        Task { [titles, summaryService] in
            await titles?.conditionsChanged()
            await summaryService?.conditionsChanged()
        }
        libraryScreen.clockChanged()
        return Task { [noticeCenter, processing, platform = environment.platform] in
            await noticeCenter.refresh()
            await processing.coordinator?.resumeSystemPause(onActivationOf: platform)
        }
    }

    /// Saves the playback position and keeps the app awake until every pending write has landed.
    func enterBackground() {
        appActiveFlag.set(false)
        precomputer?.suspend()
        Task { [titles, summaryService] in
            await titles?.conditionsChanged()
            await summaryService?.conditionsChanged()
        }
        if let semanticSearch {
            let activeFlag = appActiveFlag
            Task {
                if !activeFlag.isActive {
                    await semanticSearch.enterBackground()
                } else {
                    await semanticSearch.becameActive()
                }
            }
        }
        let token = environment.background.begin(title: String(localized: "Saving your recordings", table: "Recording"), onExpire: {})
        playback.savePosition()
        appleTitles?.setOpen(false)
        Task { [playback, library, background = environment.background] in
            await playback.settle()
            await library.settle()
            background.end(token)
        }
    }

    /// Starts the checks of the optional downloaded models after the launch work; `OptionalModelCheck` runs them one at
    /// a time, as each reads the whole file. Until its check ends a model reads as checking, not as ready; then
    /// `onModelReady` tells the feature that uses it.
    private func checkOptionalModels() {
        environment.semanticSearchModels?.refresh()
        environment.localLLMModels?.refresh()
        environment.summaryModels?.refresh()
    }

    private func registerStartup() {
        if let localLLMModels = environment.localLLMModels {
            localLLMModels.onModelReady = { [titles] in
                await titles?.conditionsChanged()
            }
            localLLMModels.onBeforeRemove = { [titles] in
                await titles?.beginPreemption()
            }
            localLLMModels.onAfterRemove = { [titles] _ in
                await titles?.endPreemption()
            }
        }
        if let summaryModels = environment.summaryModels {
            summaryModels.onBeforeRemove = { [summaryService] in
                await summaryService?.beginPreemption()
            }
            summaryModels.onAfterRemove = { [summaryService] _ in
                await summaryService?.endPreemption()
            }
        }
        processing.summaries = summaryStore
        // Reading saved notes needs no recognizer. Still settle the choice before showing
        // the Library, repairing captures or admitting a recording, import or queued job.
        var installedSpeech: Task<Void, Never>?
        if let speechModels = environment.speechModels {
            startup.register(.load) { [processors = environment.startupProcessors] in
                await speechModels.verifyBundledSpeech()
                if processors > 1 {
                    installedSpeech = Task { await speechModels.verifyInstalledSpeech() }
                } else {
                    await speechModels.verifyInstalledSpeech()
                }
            }
        }
        #if DEBUG
        if let seed = environment.launch.seed, let store = library.noteStore {
            startup.register(.load) { [environment] in
                await installedSpeech?.value
                try await TestFixtures.seed(seed, into: store, now: environment.clock.now,
                                            recognizer: environment.transcriber.recognizer,
                                            draftSpeakerSuggestion: environment.launch.draftSpeakerSuggestion,
                                            seedBookmarks: environment.launch.seedBookmarks)
            }
        }
        #endif
        startup.register(.load) { [backup] in try await backup.start() }
        startup.register(.load) { [library, recording, voices, noticeCenter] in
            await library.load(waitingFor: installedSpeech) { await recording.rebuildBareDirectories(in: $0) }
            installedSpeech = nil
            if library.loadFailure == nil { await voices.load() }
            await noticeCenter.refresh()
        }
        startup.register(.load) { [settings] in await settings.settleDraftRecognition() }
        startup.register(.recover) { [recording] in await recording.recoverInterrupted() }
        startup.register(.reconcile) { [processing, recording] in
            try await processing.reconcileOnStart(activeNoteID: recording.state.noteID)
        }
        startup.register(.voiceLinks) { [voices] in try await voices.sweepOrphans() }
        // Unreadable saved voices delete nothing; the report keeps the failure and the trash its fact, with no alert.
        startup.register(.purge) { [trash] in try await trash.purgeExpired() }
        startup.register(.sweep) { [exports, clock = environment.clock] in await exports.sweep(now: clock.now) }
        // Model directories no pin reads (earlier builds' layouts, other revisions; D51, nothing is migrated). The
        // pinned revisions and their staging directories stay, so an install that started meanwhile is not touched.
        startup.register(.sweep) { [models = environment.models] in
            await Task.detached(priority: .utility) { ModelRepository.prune(root: models) }.value
        }
    }
}

/// Thread-safe app foreground flag shared with `CAFPrefixPrecomputer` off the main actor.
private final class AppActiveFlag: Sendable {
    private let flag = Mutex(true)
    var isActive: Bool { flag.withLock { $0 } }
    func set(_ value: Bool) { flag.withLock { $0 = value } }
}

/// Shares a main-actor activity state with background model workers.
private final class ActivityFlag: Sendable {
    private let flag = Mutex(false)
    var isActive: Bool { flag.withLock { $0 } }
    func set(_ value: Bool) { flag.withLock { $0 = value } }
}

/// The saved progress of the notes when the library could not be opened: there is none.
private struct NoLibraryWork: CheckpointStoring {
    func load(_ noteID: UUID) throws -> CheckpointState? { nil }
    func save(_ state: CheckpointState, for noteID: UUID) throws { throw CocoaError(.fileWriteUnknown) }
    func discard(_ noteID: UUID) throws {}
    func exists(_ noteID: UUID) -> Bool { false }
}

extension View {
    /// Puts every store of `graph` into the environment.
    func environment(_ graph: AppGraph) -> some View {
        self
            .environment(graph.router).environment(graph.errors).environment(graph.notices)
            .environment(graph.voiceEnrollment).environment(graph.backup).environment(graph.settings).environment(graph.library).environment(graph.voices)
            .environment(graph.playback).environment(graph.processing).environment(graph.processing.progress)
            .environment(graph.recording)
            .environment(graph.imports).environment(graph.trash).environment(graph.trash.undo).environment(graph.exports)
            .environment(graph.settingsPorts)
            .environment(graph.libraryScreen).environment(graph.noteScreens)
            .environment(\.uiTesting, graph.environment.launch.marksLaunchFinished)
            #if DEBUG
            .environment(\.modelInstallRecorder, graph.environment.modelInstallRecorder)
            .environment(\.marksUITestLayout, graph.environment.launch.marksLaunchFinished)
            .environment(\.showsBadgeGallery, graph.environment.launch.badgeGallery)
            #endif
            .environment(\.clock, graph.environment.clock)
            .environment(\.modelRoot, graph.environment.models)
            .environment(\.locale, graph.environment.locale)
            .environment(\.timeZone, graph.environment.timeZone)
            .environment(\.calendar, graph.environment.calendar)
    }
}

/// Whether the launch work is done; UI-test launches show it (`launchFinished`).
@MainActor @Observable final class LaunchFinished {
    var value = false
}

/// A block observer removed when its owner goes, so an app graph replaced by a UI-test relaunch stops hearing it.
final class NotificationObserver: @unchecked Sendable {
    private let center: NotificationCenter
    private let token: any NSObjectProtocol

    /// `action` runs on the main actor; iOS posts the system notifications this observes on the main thread.
    init(center: NotificationCenter, name: Notification.Name, action: @escaping @MainActor () -> Void) {
        self.center = center
        token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { action() }
        }
    }

    deinit { center.removeObserver(token) }
}
