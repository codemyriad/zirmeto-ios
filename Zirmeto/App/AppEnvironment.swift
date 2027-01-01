import SwiftUI
import ZirmetoCohere
import ZirmetoEngine
import ZirmetoInference
import ZirmetoLlama
import ZirmetoWhistle
import ZirmetoSherpa
import ZirmetoNotebook
#if DEBUG
import ZirmetoEngineTesting
#endif

/// Everything the app is built from: where it stores files, its preferences, its clock and locale, and the adapters
/// to the device. `ZirmetoApp` resolves one at launch; the stores never read the process arguments.
@MainActor struct AppEnvironment {
    var root: URL
    var defaults: UserDefaults
    var clock: any AppClock
    /// Recording may use a separately driven scheduler while other collaborators keep their own test clock.
    var recordingClock: (any AppClock)?
    var locale: Locale
    var timeZone: TimeZone
    /// Monotonic time of transcription reports and their progress projection.
    var transcriptionUptimeMs: @Sendable () -> Int64 = TranscriptionJob.uptimeMs
    #if DEBUG
    var holdArchiveExport = false
    var suppressVoicesQuestion = false
    var draftClock: PermitClock?
    var heldAudio: FakeAudioProcessing?
    var modelInstallRecorder: FakeModelInstallRecorder?
    #endif
    var transcriber: any Transcribing
    var analyzer: any SpeakerAnalyzing
    var capture: any AudioCapture
    var microphone: any MicrophonePermission
    var liveActivity: (any LiveActivityPort)?
    var playback: any AudioPlayback
    var audio: any AudioProcessing
    var storage: any StorageProbe
    var background: any BackgroundRunner
    /// Result notifications, posted while Zirmeto is hidden.
    var notifier: any Notifier
    /// What the system offers (`LivePlatform`, or the iOS 18 facts of a UI-test launch).
    var platform: PlatformFacts
    /// A single active processor reads the notes after the installed speech check.
    var startupProcessors = ProcessInfo.processInfo.activeProcessorCount
    var launch = LaunchOptions()
    /// Where the system's time changes arrive (`UIApplication.significantTimeChangeNotification`); tests post their own.
    var timeChanges = NotificationCenter.default
    /// Where exports wait for the share sheet; the launch sweep empties it.
    var exports = URL.temporaryDirectory.appendingPathComponent("Exports", isDirectory: true)
    /// Where the pinned models (Parakeet Ultra, Silero VAD) are installed, excluded from backups.
    var models = ModelCatalog.defaultRoot
    var speechModels: SpeechModelsStore?
    var semanticSearchModels: SemanticSearchModelStore?
    var localLLMModels: LocalLLMModelStore?
    var summaryModels: LocalLLMModelStore?
    /// Backend loader for on-device meeting summarization (live uses `LlamaLocalLLMBackend`; tests may inject a fake).
    var summaryBackendLoader: MeetingSummaryService.BackendLoader?
    /// The local models that may refine titles (`qwen3.5-0.8b-q4_k_m` via `ZirmetoLlama` when installed and eligible).
    var titleModels: @Sendable () async -> [TitleRefinementModel] = { [] }
    var downloadTranscriber: (any Transcribing)?
    var parakeetDownloadTranscriber: (any Transcribing)?
    /// Apple's on-device model for titles: only the live app has it, so no test's titles depend on the machine it runs on.
    var appleTitleModel: AppleTitleModel?

    /// What a UI-test launch asks for.
    struct LaunchOptions {
        var seed: Seed?
        /// Internal-only isolated library for device diagnostics; never the person's recordings.
        var whistleLab = false
        /// A note to open once the library is ready.
        var openFixture: OpenFixture?
        /// Restores the navigation stack saved with the scene.
        var restoresNavigation = true
        /// Shows the UI tests when the launch work is done (`launchFinished`).
        var marksLaunchFinished = false
        /// What the `launchFinished` marker carries: the token of the UI-test relaunch that built this environment.
        var token = ""
        #if DEBUG
        var badgeGallery = false
        var failedImportFixture = false
        var importingFixture = false
        var draftSpeakerSuggestion = false
        var seedBookmarks = false
        var backupExcluded = false
        #endif
    }

    enum OpenFixture: Equatable {
        case newest
        case note(UUID)
    }

    /// Named sets of notes for UI tests and screenshots. `statuses` has a note for each Library row status but
    /// Recording (the recording seed shows that one); `reading` is `search` with word times in the fixture's
    /// passages, so playback highlights one word.
    enum Seed: String, CaseIterable {
        case libraryFilters, importedProvenance, library, search, speakers, trash, voices, staleVoices, processing, recording, statuses, long, reading, brandSpeakers, oneSpeaker
    }

    var calendar: Calendar {
        var calendar = Calendar.current
        calendar.locale = locale
        calendar.timeZone = timeZone
        return calendar
    }

    /// The pre-Whistle device backend, retained for legacy jobs and as the downloadable Parakeet candidate.
    /// New defaults are chosen by the live D78 router, independently of file presence or download consent.
    static func speechTranscriber(models: PinnedModels,
                                  physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory,
                                  defaults: UserDefaults = .standard,
                                  platform: PlatformFacts) -> any Transcribing {
        if SherpaRuntime.isLinked && SpeechCapability.parakeetCapable(physicalMemory: physicalMemory) {
            let battery = UIDeviceBattery()
            let parakeet = ParakeetTranscriber(models: .init(installer: models.installer, root: models.root,
                                                    online: { NetworkPath.shared.isOnline }),
                                      runtime: SherpaRuntime.speech,
                                      isCharging: { battery.reading()?.charging == true })
            return parakeet
        }
        // This is a candidate adapter, not a claim of availability. Its public Speech checks select Apple only
        // when this device and the requested locale support it, before consent/queue admission and before decode.
        return appleSpeechCandidate(platform: platform)
    }

    /// The adapter of a job stored without a recognizer: the device's first one as it was when such jobs were stored
    /// (`SpeechCapability.legacyJobsAreParakeets`), which on a 4 GB device is Apple's slot although `first` is now
    /// Parakeet.
    static func legacySpeechTranscriber(first: any Transcribing, apple: any Transcribing,
                                        physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> any Transcribing {
        first.recognizer == .parakeet && !SpeechCapability.legacyJobsAreParakeets(physicalMemory: physicalMemory) ? apple : first
    }

    /// Apple's adapter where the facts say the system has Apple speech, else the candidate that refuses every job. The
    /// only place the app builds Apple's adapter: `LivePlatform.facts` has Apple speech exactly from iOS 26, and the
    /// availability check keeps facts made by hand (tests, the `--ios18-platform` launch) from reaching it below.
    static func appleSpeechCandidate(platform: PlatformFacts) -> any Transcribing {
        if platform.appleSpeech, #available(iOS 26.0, *) { return AppleSpeechTranscriber() }
        return UnavailableSpeechTranscriber()
    }

    /// Android's speaker pipeline (streaming Sortformer and CAM++) over the catalog's pinned files, which the shared
    /// installer fetches. Without the native runtime the speaker models are unsupported.
    static func speakerAnalyzer(models: PinnedModels) -> SpeakerAnalyzer {
        let battery = UIDeviceBattery()
        return SpeakerAnalyzer(models: SpeakerModels(repository: models.repository, installer: models.installer),
                               runtime: SherpaRuntime.speakers, isCharging: { battery.reading()?.charging == true })
    }

    static func live() -> AppEnvironment {
        let laboratory = InternalWhistle.isInternalBuild && ProcessInfo.processInfo.arguments.contains("--internal-whistle-lab")
        let root = URL.applicationSupportDirectory.appendingPathComponent(laboratory ? "WhistleLab" : "Zirmeto", isDirectory: true)
        let defaults = laboratory ? UserDefaults(suiteName: "io.codemyriad.zirmeto.whistle-lab")! : .standard
        let modelRoot = laboratory ? root.appendingPathComponent("Models", isDirectory: true) : ModelCatalog.defaultRoot
        let storage = FileSystemStorageProbe()
        let platform = LivePlatform.facts
        #if arch(arm64)
        let arm64 = true
        #else
        let arm64 = false
        #endif
        // Whistle is retired (D-1662 / D-1665); historical Whistle transcripts remain readable.
        let whistleCapability = WhistleCapability.bundled(arm64: arm64,
            osSupported: false, cpuSupported: false,
            bundleVerified: false, physicalMemory: ProcessInfo.processInfo.physicalMemory)
        let cohereLinked = CohereRuntime.isAvailable
        @MainActor final class StoreRef { weak var value: SpeechModelsStore? }
        let storeRef = StoreRef()
        let models = PinnedModels(root: modelRoot, defaults: defaults, storage: storage,
            onInstallChange: { status in
                Task { @MainActor in
                    if let speechModels = storeRef.value {
                        AppEnvironment.modelInstallerChanged(status, speechModels: speechModels)
                    }
                }
            })
        let speechModels = SpeechModelsStore(root: modelRoot, defaults: defaults, storage: storage,
            whistle: whistleCapability, parakeetLinked: SherpaRuntime.isLinked, platform: platform,
            cohereLinked: cohereLinked)
        storeRef.value = speechModels
        @MainActor final class SemanticStoreRef { weak var value: SemanticSearchModelStore? }
        let semanticStoreRef = SemanticStoreRef()
        let semanticInstall = SemanticSearchInstall(
            repository: models.repository,
            storage: storage,
            online: { NetworkPath.shared.isOnline },
            onChange: { state in
                Task { @MainActor in
                    semanticStoreRef.value?.applyInstallState(state)
                }
            }
        )
        let semanticSearchModels = SemanticSearchModelStore(root: modelRoot, installer: semanticInstall)
        semanticStoreRef.value = semanticSearchModels
        @MainActor final class LocalLLMStoreRef { weak var value: LocalLLMModelStore? }
        let localLLMStoreRef = LocalLLMStoreRef()
        let directFetcher = DirectPinnedModelFetcher(
            fetcher: ArtifactFetcher(transport: URLSessionTransport(userAgent: PinnedModels.userAgent), storage: storage),
            decoder: ZstdDecompressor()
        )
        let localLLMInstall = LocalLLMModelInstall(
            model: ModelCatalog.titleRefinement,
            root: modelRoot,
            fetcher: directFetcher,
            storage: storage,
            online: { NetworkPath.shared.isOnline },
            ready: {
                LlamaRuntime.isAvailable
                    && TitleRefinementPolicy.fitsTitleOnlyModel(availableMemoryBytes: TranscriptionJob.availableMemory())
            },
            onChange: { state in
                Task { @MainActor in
                    localLLMStoreRef.value?.updateInstallState(state)
                }
            }
        )
        let localLLMModels = LocalLLMModelStore(
            model: ModelCatalog.titleRefinement,
            root: modelRoot,
            installer: localLLMInstall
        )
        localLLMStoreRef.value = localLLMModels
        let summaryModels = Self.makeSummaryModelStore(
            root: modelRoot,
            summaryModels: ModelCatalog.summaryModels,
            fetcher: directFetcher,
            storage: storage,
            online: { NetworkPath.shared.isOnline }
        )
        let first = speechTranscriber(models: models, defaults: defaults, platform: platform)
        let apple = appleSpeechCandidate(platform: platform)
        let legacy = legacySpeechTranscriber(first: first, apple: apple)
        let whistle = WhistleTranscriber(acceptance: whistleCapability, memoryReport: InternalWhistle.writeReport,
            acceptanceProvider: { speechModels.whistleCapability })
        var candidates: [any Transcribing] = [apple, whistle]
        if first.recognizer == .parakeet { candidates.append(first) }
        var cohereTranscriber: CohereTranscriber?
        if cohereLinked && SpeechCapability.cohereCapable(physicalMemory: ProcessInfo.processInfo.physicalMemory) {
            let cohere = CohereTranscriber(
                models: .init(installer: models.installer, root: models.root, online: { NetworkPath.shared.isOnline }),
                runtime: CohereRuntime.speech(makeDetector: SherpaRuntime.speech.makeDetector)
            )
            cohereTranscriber = cohere
            candidates.append(cohere)
        }
        let speech = RoutedTranscriber(legacy: legacy, candidates: candidates) { speechModels.selectedRecognizer() }
        var value = AppEnvironment(
            root: root,
            defaults: defaults, clock: SystemClock(), locale: .autoupdatingCurrent, timeZone: .autoupdatingCurrent,
            transcriber: speech, analyzer: speakerAnalyzer(models: models),
            capture: AVCaptureAdapter(), microphone: AVMicrophonePermission(), liveActivity: ActivityKitAdapter(),
            playback: AVPlaybackAdapter(), audio: LocalAudioProcessing(), storage: storage,
            background: UIKitBackgroundRunner(platform: platform), notifier: UNNotifier(), platform: platform)
        value.speechModels = speechModels
        value.semanticSearchModels = semanticSearchModels
        value.localLLMModels = localLLMModels
        value.summaryModels = summaryModels
        value.titleModels = {
            guard LlamaRuntime.isAvailable else { return [] }
            let descriptor = ModelCatalog.titleRefinement
            guard descriptor.ready(in: modelRoot),
                  ModelVerifier.shared.isChecked(descriptor, in: modelRoot) else { return [] }
            let availableMemory = TranscriptionJob.availableMemory()
            // Require known 1.2 GB (decimal) headroom for qwen3.5-0.8b-q4_k_m weights + q8_0 KV cache + runtime.
            let fits = TitleRefinementPolicy.fitsTitleOnlyModel(availableMemoryBytes: availableMemory)
            let modelPath = descriptor.path(in: modelRoot, ModelCatalog.titleRefinementFilename)
            let modelName = descriptor.pin
            return [
                TitleRefinementModel(
                    id: descriptor.id,
                    path: .titleOnly,
                    additionalBytes: descriptor.artifactBytes,
                    consented: true,
                    installed: true,
                    pinned: true,
                    fits: fits,
                    contextSize: 4096,
                    load: {
                        try LlamaLocalLLMBackend(config: LlamaConfig(
                            modelPath: modelPath,
                            modelName: modelName,
                            ctxSize: 4096,
                            kvCache: "q8_0",
                            flashAttn: true
                        ))
                    }
                )
            ]
        }
        value.summaryBackendLoader = SummaryModelResolver.makeBackendLoader(
            root: modelRoot,
            summaryModels: ModelCatalog.summaryModels,
            verifier: .shared,
            isRuntimeAvailable: { LlamaRuntime.isAvailable },
            makeBackend: { resolved in
                try LlamaLocalLLMBackend(config: LlamaConfig(
                    modelPath: resolved.modelPath,
                    modelName: resolved.modelPin,
                    runtimeConfig: resolved.runtimeConfig
                ))
            }
        )
        value.downloadTranscriber = cohereTranscriber ?? (first.recognizer == .parakeet ? first : speech)
        value.parakeetDownloadTranscriber = first.recognizer == .parakeet ? first : nil
        value.appleTitleModel = .system
        if laboratory {
            value.models = modelRoot
            value.exports = root.appendingPathComponent("Exports", isDirectory: true)
            value.launch.whistleLab = true
            value.launch.restoresNavigation = false
        }
        return value
    }

    /// Builds the pinned summary-model installer and store for the device's eligible tier when `summaryModels`
    /// contains a published `MODELS.md` pin for that tier's recommended model. Returns `nil` when no pinned summary
    /// model is published for the eligible tier (per `HARMONY.md` / `LOCAL-LLM-TIERS.md`: catalog entries alone
    /// never authorize downloads).
    static func makeSummaryModelStore(
        root: URL,
        summaryModels: [ModelDescriptor] = ModelCatalog.summaryModels,
        selection: LocalLLMTierSelection? = nil,
        fetcher: DirectPinnedModelFetcher,
        verifier: ModelVerifier = .shared,
        storage: any StorageProbe,
        online: @escaping @Sendable () -> Bool
    ) -> LocalLLMModelStore? {
        guard !summaryModels.isEmpty else { return nil }
        let resolvedSelection: LocalLLMTierSelection
        if let selection {
            resolvedSelection = selection
        } else {
            let hw = IOSLocalLLMHardwareProbe(storage: storage, storageURL: root).probe()
            resolvedSelection = LocalLLMTierSelector.select(hardware: hw)
        }
        guard let modelId = resolvedSelection.recommendedModelId,
              let descriptor = ModelCatalog.summaryModel(for: modelId, in: summaryModels) else {
            return nil
        }
        @MainActor final class SummaryStoreRef { weak var value: LocalLLMModelStore? }
        let ref = SummaryStoreRef()
        let install = LocalLLMModelInstall(
            model: descriptor,
            root: root,
            fetcher: fetcher,
            verifier: verifier,
            storage: storage,
            online: online,
            onChange: { state in
                Task { @MainActor in
                    ref.value?.updateInstallState(state)
                }
            }
        )
        let store = LocalLLMModelStore(
            model: descriptor,
            root: root,
            verifier: verifier,
            installer: install
        )
        ref.value = store
        return store
    }

    /// A shared install may finish while speech verification is still running. Notify the graph's model readiness
    /// callback directly on idle instead of relying on SpeechModelsStore.refresh() publishing a new speech state.
    static func modelInstallerChanged(_ status: PinnedModelInstaller.Status, speechModels: SpeechModelsStore) {
        speechModels.installerChanged(status)
        if case .idle = status { speechModels.onChange() }
    }

    /// The environment the process arguments ask for.
    static func resolve(arguments: [String] = ProcessInfo.processInfo.arguments) -> AppEnvironment {
        #if DEBUG
        if arguments.contains("--ui-testing") { return uiTesting(arguments: arguments) }
        #endif
        return live()
    }
}

#if DEBUG
extension AppEnvironment {
    /// Thursday 8 October 2026, 09:41 UTC: every UI-test launch sees the same "today".
    static let uiTestingNow = Date(timeIntervalSince1970: 1_791_452_460)

    /// One runner for every graph of the process: BGTaskScheduler takes a task identifier's handler once a process,
    /// and a relaunch inside the app builds a second graph. The iOS 18 facts get one that never asks for continued
    /// processing.
    private static let uiTestingBackground = UIKitBackgroundRunner(platform: LivePlatform.facts)
    private static let uiTestingFiniteBackground = UIKitBackgroundRunner(platform: .iOS18)

    /// The environment of UI-test launch arguments. A relaunch inside the running app (`UITestRelaunch`) passes
    /// `inProcess` and its `token`.
    static func uiTesting(arguments: [String], inProcess: Bool = false, token: String = "") -> AppEnvironment {
        let draftSpeakerSuggestion = arguments.contains("--draft-speaker-suggestion")
        var environment = uiTesting(reset: arguments.contains("--reset-test-data"), seed: seed(in: arguments),
                  openFixture: fixture(in: arguments), modelsMissing: arguments.contains("--models-missing"),
                  modelDownloading: arguments.contains("--model-downloading"),
                  holdModelDownload: arguments.contains("--hold-model-download"),
                  holdCompression: arguments.contains("--hold-compression"),
                  draftGrowing: arguments.contains("--draft-growing"),
                  draftSpeakerSuggestion: draftSpeakerSuggestion,
                  speakersReady: arguments.contains("--speakers-ready"),
                  parakeet: arguments.contains("--parakeet"),
                  microphoneDenied: arguments.contains("--microphone-denied"),
                  notificationsDenied: arguments.contains("--notifications-denied"),
                  heldCapture: arguments.contains("--capture-held"), region: value(after: "-AppleLocale", in: arguments),
                  speechFailure: value(after: "--speech-unavailability", in: arguments), bundledSpeech: arguments.contains("--d78"),
                  bundledCapable: arguments.contains("--d78-capable"), bundledVerified: arguments.contains("--d78-verified"),
                  platform: arguments.contains("--ios18-platform") ? .iOS18 : LivePlatform.facts,
                  semanticModelReady: arguments.contains("--semantic-model-ready"),
                  semanticModelOffline: arguments.contains("--semantic-model-offline"),
                  semanticModelHoldDownload: arguments.contains("--semantic-model-hold-download"),
                  stagePartialSpeakerDownload: arguments.contains("--stage-partial-speaker-download"),
                  inProcess: inProcess, token: token)
        environment.holdArchiveExport = arguments.contains("--hold-archive-export")
        environment.suppressVoicesQuestion = !arguments.contains("--ask-voices")
        environment.launch.badgeGallery = arguments.contains("--badge-gallery")
        environment.launch.failedImportFixture = arguments.contains("--failed-import-fixture")
        environment.launch.importingFixture = arguments.contains("--importing-fixture")
        environment.launch.draftSpeakerSuggestion = draftSpeakerSuggestion
        environment.launch.seedBookmarks = arguments.contains("--seed-bookmarks")
        environment.launch.backupExcluded = arguments.contains("--backup-excluded")
        return environment
    }

    /// A separate library and preferences, a fixed clock and en_US formatting (or the region of `-AppleLocale`, for the
    /// Italian screenshots). Transcription is faked; the recording seed also fakes the microphone and its permission. With `modelsMissing` the speech and speaker models
    /// are not installed, so a Transcribe asks for the download first; with `modelDownloading` (`--model-downloading`)
    /// the processing seed's job stays in its speech model download at 46 %, and with `draftGrowing` (`--draft-growing`)
    /// its draft grows only when a UI-test append command grants results. `heldCapture` (`--capture-held`) starts the recording seed's
    /// capture 24 minutes in and holds it after 7 s of speech-like levels, with 64 GiB free, for the screenshots. Speaker models are installed on the recording and processing seeds
    /// only, or on any seed with `speakersReady` (`--speakers-ready`), whose speaker step finds the fixture's two voices
    /// taking turns; the processing seed's job has measured its pace, so its card shows a time left.
    /// Notifications are never asked for and count as allowed, so no banner says they are off, unless
    /// `notificationsDenied` (`--notifications-denied`) turns them off. With `parakeet` (`--parakeet`) the fake
    /// transcriber stands for Parakeet Ultra, as on a device that can hold it: the model download screen and the
    /// speech row show Ultra's sizes. `platform` (`--ios18-platform` for the iOS 18 facts) is what the system offers:
    /// without Apple speech the default device has no recognizer that can run, so its transcriber refuses every job,
    /// and the background runner never asks for continued processing.
    static func uiTesting(reset: Bool, seed: Seed?, openFixture: OpenFixture? = nil,
                          modelsMissing: Bool = false, modelDownloading: Bool = false, holdModelDownload: Bool = false,
                          holdCompression: Bool = false, draftGrowing: Bool = false,
                          draftSpeakerSuggestion: Bool = false,
                          speakersReady: Bool = false, parakeet: Bool = false,
                          microphoneDenied: Bool = false,
                          notificationsDenied: Bool = false, heldCapture: Bool = false, region: String? = nil,
                          speechFailure: String? = nil, bundledSpeech: Bool = false, bundledCapable: Bool = false, bundledVerified: Bool = false,
                          platform: PlatformFacts = LivePlatform.facts,
                          semanticModelReady: Bool = false,
                          semanticModelOffline: Bool = false,
                          semanticModelHoldDownload: Bool = false,
                          stagePartialSpeakerDownload: Bool = false,
                          inProcess: Bool = false, token: String = "") -> AppEnvironment {
        let storage = UITestStorage.generation(reset: reset, inProcess: inProcess)
        let root = storage.root
        let defaults = UserDefaults(suiteName: storage.suite) ?? .standard
        let status: ModelPartStatus = modelsMissing && !bundledSpeech ? .notDownloaded : .ready
        let recognizer: SpeechRecognizer = bundledSpeech ? .whistle : (parakeet ? .parakeet : .appleSpeech)
        let script: FakeTranscriber.Script = switch seed {
        case .recording where draftGrowing:
            .growing(TestFixtures.continuityDraft, every: .milliseconds(1_200),
                     total: Double(TestFixtures.continuityDraft.count) * 3, completes: true)
        case .processing where modelDownloading: .downloading(fraction: 0.46)
        case .processing where draftGrowing:
            .growing(draftSpeakerSuggestion ? TestFixtures.processingSpeakerDraft : TestFixtures.growingDraft,
                     every: .milliseconds(1_200), total: TestFixtures.processingDuration)
        case .processing:
            .frozen(done: 0.62 * TestFixtures.processingDuration, total: TestFixtures.processingDuration,
                    draft: draftSpeakerSuggestion ? TestFixtures.processingSpeakerDraft : TestFixtures.processingDraft,
                    pace: TestFixtures.processingPace)
        case .statuses:
            .frozen(done: 0.62 * TestFixtures.processingDuration, total: TestFixtures.processingDuration)
        default:
            .returns(TestFixtures.transcribedSegments, total: TestFixtures.fixtureDuration)
        }
        let installRecorder = FakeModelInstallRecorder(holdDownload: holdModelDownload)
        let draftClock = draftGrowing ? PermitClock(now: uiTestingNow) : nil
        let pacingClock: any AppClock = if let draftClock { draftClock } else { FakeClock(now: uiTestingNow) }
        let transcriber = FakeTranscriber(script, status: status, recognizer: recognizer, clock: pacingClock, installRecorder: installRecorder)
        // Without Apple speech the Apple slot holds the candidate that refuses every job.
        let unavailable: (any Transcribing)? = platform.appleSpeech ? nil : UnavailableSpeechTranscriber()
        // The recording seed tells the speakers apart, as a walk from recording to naming needs; the processing seed's
        // job has its speaker step ahead.
        let analyzer = switch seed {
        case .recording where draftGrowing: FakeAnalyzer(analysis: TestFixtures.continuityAnalysis, installRecorder: installRecorder)
        case .recording, _ where speakersReady && !modelsMissing: FakeAnalyzer(analysis: TestFixtures.recordingAnalysis, installRecorder: installRecorder)
        case .processing where !modelsMissing: FakeAnalyzer(installRecorder: installRecorder)
        default: FakeAnalyzer(modelIdentity: nil, installRecorder: installRecorder)
        }
        let heldAudio: FakeAudioProcessing?
        if holdCompression {
            let fake = FakeAudioProcessing(duration: 72, opensAnyFile: true)
            fake.set(held: true)
            heldAudio = fake
        } else {
            heldAudio = nil
        }
        let audio: any AudioProcessing = if let heldAudio { heldAudio } else { LocalAudioProcessing() }
        var value = AppEnvironment(
            root: root, defaults: defaults, clock: FixedClock(now: uiTestingNow),
            locale: Locale(identifier: region ?? "en_US"), timeZone: TimeZone(identifier: "UTC") ?? .gmt,
            transcriber: recognizer == .appleSpeech ? unavailable ?? transcriber : transcriber, analyzer: analyzer,
            capture: seed != .recording ? AVCaptureAdapter()
                : heldCapture ? FakeCapture(levels: TestFixtures.speechLevels, heldAt: TestFixtures.heldCaptureStart) : FakeCapture(),
            microphone: microphoneDenied ? FakeMicrophonePermission(access: .denied, answer: false) : (seed == .recording ? FakeMicrophonePermission() : AVMicrophonePermission() as any MicrophonePermission),
            liveActivity: ActivityKitAdapter(), playback: AVPlaybackAdapter(captureSeeks: true),
            audio: audio,
            // A held capture also holds the free space, so its hint reads the same on every run.
            storage: heldCapture ? FakeStorage() : FileSystemStorageProbe(),
            background: platform.continuedProcessing ? uiTestingBackground : uiTestingFiniteBackground,
            notifier: FakeNotifier(auth: notificationsDenied ? .denied : .authorized), platform: platform,
            launch: LaunchOptions(seed: seed, openFixture: openFixture, restoresNavigation: false, marksLaunchFinished: true,
                                  token: token),
            models: root.appendingPathComponent("ZirmetoModels", isDirectory: true))
        value.modelInstallRecorder = installRecorder
        value.draftClock = draftClock
        value.heldAudio = heldAudio
        let pacingStart = uiTestingNow
        value.transcriptionUptimeMs = { Int64((pacingClock.now.timeIntervalSince(pacingStart) * 1_000).rounded()) }
        if bundledSpeech {
            let capability = WhistleCapability(arm64: true, operatingSystemSupported: false, bundleVerified: false,
                pipelineAccepted: false, deviceAccepted: false)
            let parakeetDir = ModelCatalog.parakeet.directory(in: value.models)
            let cohereDir = ModelCatalog.cohereNano.directory(in: value.models)
            if bundledVerified {
                try? FileManager.default.createDirectory(at: parakeetDir, withIntermediateDirectories: true)
                try? Data("notice".utf8).write(to: parakeetDir.appendingPathComponent(ModelDescriptor.noticeFile))
            }
            if !modelsMissing {
                try? FileManager.default.createDirectory(at: cohereDir, withIntermediateDirectories: true)
                try? Data("notice".utf8).write(to: cohereDir.appendingPathComponent(ModelDescriptor.noticeFile))
                defaults.set(NSNumber(value: Int64((uiTestingNow.timeIntervalSince1970 * 1000).rounded())), forKey: SettingsKeys.modelsConsentAt)
            }
            let parakeetInstalled: @Sendable () -> Bool = {
                bundledVerified && FileManager.default.fileExists(atPath: parakeetDir.path)
            }
            let cohereInstalled: @Sendable () -> Bool = {
                FileManager.default.fileExists(atPath: cohereDir.path)
            }
            let speechModels = SpeechModelsStore(root: value.models, defaults: defaults, storage: FakeStorage(),
                whistle: capability, parakeetLinked: true, platform: platform, physicalMemory: (bundledCapable ? 6 : 3) << 30,
                availableMemory: { ParakeetMemory.beforeLoadBytes }, installed: parakeetInstalled,
                verified: parakeetInstalled, verify: parakeetInstalled,
                cohereLinked: true, cohereInstalled: cohereInstalled, cohereVerified: cohereInstalled, verifyCohere: cohereInstalled)
            let cohere = FakeTranscriber(script, status: modelsMissing ? .notDownloaded : .ready, recognizer: .cohereNano, clock: pacingClock, installRecorder: installRecorder)
            let parakeet = FakeTranscriber(script, status: bundledVerified ? .ready : .notDownloaded, recognizer: .parakeet, clock: pacingClock, installRecorder: installRecorder)
            let legacy = unavailable ?? FakeTranscriber(script, recognizer: .appleSpeech, clock: pacingClock, installRecorder: installRecorder)
            let speech = RoutedTranscriber(legacy: legacy, candidates: [transcriber, cohere, parakeet]) { speechModels.selectedRecognizer() }
            value.transcriber = speech
            value.downloadTranscriber = cohere
            value.parakeetDownloadTranscriber = bundledCapable ? parakeet : nil
            value.speechModels = speechModels
        }
        if let speechFailure { value.transcriber = FakeUnavailableTranscriber(speechFailure == "hardware" ? .model : .unsupportedLanguage) }
        if stagePartialSpeakerDownload, let download = ModelCatalog.diarizationModel.download {
            let stage = ModelCatalog.diarization.staging(in: value.models)
            try? FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
            let partURL = stage.appendingPathComponent("\(download.sha256).part")
            FileManager.default.createFile(atPath: partURL.path, contents: nil)
            if let handle = try? FileHandle(forWritingTo: partURL) {
                try? handle.truncate(atOffset: 20_000_000)
                try? handle.close()
            }
        }
        value.semanticSearchModels = makeTestingSemanticSearchModels(
            root: value.models,
            readyFlag: semanticModelReady,
            offlineFlag: semanticModelOffline,
            holdDownloadFlag: semanticModelHoldDownload
        )
        return value
    }

    private static func makeTestingSemanticSearchModels(
        root: URL,
        readyFlag: Bool,
        offlineFlag: Bool,
        holdDownloadFlag: Bool
    ) -> SemanticSearchModelStore {
        let modelDir = ModelCatalog.semanticSearch.directory(in: root)
        if readyFlag {
            try? FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
            try? Data("notice".utf8).write(to: modelDir.appendingPathComponent(ModelDescriptor.noticeFile))
        }
        let isInstalled: @Sendable () -> Bool = {
            FileManager.default.fileExists(atPath: modelDir.appendingPathComponent(ModelDescriptor.noticeFile).path)
        }
        @MainActor final class SemanticStoreRef { weak var value: SemanticSearchModelStore? }
        let storeRef = SemanticStoreRef()
        let installer = SemanticSearchInstall(
            root: root,
            storage: FakeStorage(),
            online: { !offlineFlag },
            onChange: { state in
                Task { @MainActor in
                    storeRef.value?.applyInstallState(state)
                }
            },
            installAction: { _, progress in
                if holdDownloadFlag {
                    progress((ModelCatalog.semanticSearch.downloadBytes * 45) / 100, false)
                    while !Task.isCancelled {
                        try await Task.sleep(for: .milliseconds(50))
                    }
                    throw CancellationError()
                }
                progress(ModelCatalog.semanticSearch.downloadBytes / 2, false)
                progress(ModelCatalog.semanticSearch.downloadBytes, true)
                try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
                try Data("notice".utf8).write(to: modelDir.appendingPathComponent(ModelDescriptor.noticeFile))
            }
        )
        let store = SemanticSearchModelStore(
            root: root,
            installed: isInstalled,
            verified: isInstalled,
            verify: isInstalled,
            installer: installer
        )
        storeRef.value = store
        return store
    }

    /// `--seed <name>`; `--seed-test-data` is the library seed.
    private static func seed(in arguments: [String]) -> Seed? {
        if let name = value(after: "--seed", in: arguments) { return Seed(rawValue: name) }
        return arguments.contains("--seed-test-data") ? .library : nil
    }

    private static func value(after option: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: option), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }

    /// `--open-fixture [note id]`: the given note, or the newest.
    private static func fixture(in arguments: [String]) -> OpenFixture? {
        guard let index = arguments.firstIndex(of: "--open-fixture") else { return nil }
        let id = arguments.indices.contains(index + 1) ? UUID(uuidString: arguments[index + 1]) : nil
        return id.map(OpenFixture.note) ?? .newest
    }
}
#endif

/// The catalog's models of one app run (Parakeet Ultra, Silero VAD, the diarizer and CAM++ under `root`): one
/// repository and one installer, which speech and the speaker models share, so one install runs at a time and a job
/// that joins the standalone download fetches each file once (Android's single `ModelInstallOwner`). The fetcher
/// resumes with Range and decompresses each file's seekable Zstandard; the repository reads the speech consent from
/// `defaults`. Every request to the model host names the app in `userAgent` (D54).
struct PinnedModels: Sendable {
    let root: URL
    let repository: ModelRepository
    let installer: PinnedModelInstaller

    /// `fetcher` replaces the model host in tests.
    init(root: URL, defaults: UserDefaults, storage: any StorageProbe, userAgent: String = PinnedModels.userAgent,
         fetcher: (any ModelFetching)? = nil,
         onInstallChange: @escaping @Sendable (PinnedModelInstaller.Status) -> Void = { _ in }) {
        let fetcher = fetcher ?? NetworkModelFetcher(
            fetcher: ArtifactFetcher(transport: URLSessionTransport(userAgent: userAgent), storage: storage),
            decoder: ZstdDecompressor())
        self.root = root
        repository = ModelRepository(root: root, consent: DefaultsModelConsent(defaults: defaults), fetcher: fetcher)
        installer = PinnedModelInstaller(models: repository, storage: storage, online: { NetworkPath.shared.isOnline },
            bundledDetectorReady: {
                guard let url = Bundle.main.resourceURL?
                    .appendingPathComponent("Whistle", isDirectory: true)
                    .appendingPathComponent("silero-vad-6.3.onnx"),
                    let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                    let size = (attrs[.size] as? NSNumber)?.int64Value else { return false }
                return size == ModelCatalog.sileroVad.size
            }, onChange: onInstallChange)
    }
}

extension PinnedModels {
    /// `CassiniTalk/<CFBundleShortVersionString> (iOS <version>; build <CFBundleVersion>)` (D54), read once from the
    /// app's bundle and the system: the version a person sees in Settings, never a literal.
    static let userAgent = ModelUserAgent.string(
        version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
        system: ProcessInfo.processInfo.operatingSystemVersion,
        build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown")
}

/// The speech consent the model repository reads (`models.consentAt`, as `SettingsStore` writes it), before the stores
/// exist. The speaker models have a consent of their own, which the job and the download screen check; their install
/// is granted, so this only feeds the repository's status.
struct DefaultsModelConsent: ModelConsentRecords, @unchecked Sendable {
    let defaults: UserDefaults

    func consentAt() async -> Date? {
        (defaults.object(forKey: SettingsKeys.modelsConsentAt) as? NSNumber)
            .map { Date(timeIntervalSince1970: Double($0.int64Value) / 1000) }
    }

    func recordConsent() async {
        defaults.set(NSNumber(value: Int64((Date().timeIntervalSince1970 * 1000).rounded())), forKey: SettingsKeys.modelsConsentAt)
    }

    func recordDeclined() async {
        defaults.set(NSNumber(value: Int64((Date().timeIntervalSince1970 * 1000).rounded())), forKey: SettingsKeys.modelsDeclinedAt)
    }
}

extension EnvironmentValues {
    #if DEBUG
    @Entry var marksUITestLayout = false
    @Entry var showsBadgeGallery = false
    #endif
    /// The clock dates are shown against.
    @Entry var clock: any AppClock = SystemClock()
    /// Screens restore what they saved with the scene, such as the library search.
    @Entry var restoresSceneState = true
    /// Where the pinned models are installed (`AppEnvironment.models`); About reads the model host's notices there.
    @Entry var modelRoot: URL = ModelCatalog.defaultRoot
}
