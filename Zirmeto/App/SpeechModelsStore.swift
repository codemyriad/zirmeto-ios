import Foundation
import Observation
import Synchronization
import os
import ZirmetoEngine
import ZirmetoNotebook
import ZirmetoWhistle

/// D78's live model choice and two suggestion placements. Hashing stays off the UI and cooperative executors.
@MainActor @Observable final class SpeechModelsStore {
    private struct Selection: Sendable {
        var installation: ParakeetInstallation = .missing
        var cohereInstallation: ParakeetInstallation = .missing
        var preference: SpeechModelPreference = .automatic
    }
    private enum Key {
        static let preference = "speech.modelPreference"
        static let legacyCohereFinalProfile = "speech.cohereFinalProfile"
        static let suggestion = "speech.parakeetSuggestion"
        static let announced = "speech.parakeetDefaultAnnounced"
    }
    nonisolated private let selection = Mutex(Selection())
    nonisolated private let whistle: Mutex<WhistleCapability>
    nonisolated let parakeetCapable: Bool
    nonisolated let cohereCapable: Bool
    nonisolated private let platform: PlatformFacts
    nonisolated private let physicalMemory: UInt64
    nonisolated private let availableMemory: @Sendable () -> Int64?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let root: URL
    @ObservationIgnored private let storage: any StorageProbe
    nonisolated private let installed: @Sendable () -> Bool
    nonisolated private let verified: @Sendable () -> Bool
    @ObservationIgnored private let verify: @Sendable () throws -> Bool
    nonisolated private let cohereInstalled: @Sendable () -> Bool
    nonisolated private let cohereVerified: @Sendable () -> Bool
    @ObservationIgnored private let verifyCohere: @Sendable () throws -> Bool
    @ObservationIgnored private let cohereInstaller: CohereNanoInstall?
    @ObservationIgnored private let verifyBundle: @Sendable () async -> Bool
    @ObservationIgnored private var verificationTask: Task<Void, Never>?
    @ObservationIgnored private var cohereVerificationTask: Task<Void, Never>?
    @ObservationIgnored private var speechInstalling = false
    @ObservationIgnored private var installationRevision = 0
    @ObservationIgnored private var cohereInstallationRevision = 0
    @ObservationIgnored var onChange: @MainActor () -> Void = {}
    @ObservationIgnored var onDownload: @MainActor () -> Void = {}
    private(set) var whistleAvailable: Bool
    private(set) var installation: ParakeetInstallation = .missing
    private(set) var parakeetInstallPercent: Int?
    private(set) var cohereInstallation: ParakeetInstallation = .missing
    private(set) var cohereInstallState: CohereNanoInstall.State = .idle
    private(set) var suggestion: ParakeetSuggestionState
    private(set) var promotionVisible = false
    private var afterWhistleVisible = false
    private(set) var preference: SpeechModelPreference

    init(root: URL, defaults: UserDefaults, storage: any StorageProbe, whistle: WhistleCapability,
         parakeetLinked: Bool, platform: PlatformFacts, physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory,
         availableMemory: @escaping @Sendable () -> Int64? = { let n = os_proc_available_memory(); return n > 0 ? Int64(n) : nil },
         installed: (@Sendable () -> Bool)? = nil, verified: (@Sendable () -> Bool)? = nil,
         verify: (@Sendable () throws -> Bool)? = nil,
         cohereLinked: Bool = false,
         cohereInstalled: (@Sendable () -> Bool)? = nil, cohereVerified: (@Sendable () -> Bool)? = nil,
         verifyCohere: (@Sendable () throws -> Bool)? = nil,
         cohereInstaller: CohereNanoInstall? = nil,
         verifyBundle: @escaping @Sendable () async -> Bool = { await WhistleRuntime.verifyBundle() }) {
        self.verifyBundle = verifyBundle
        whistleAvailable = whistle.available
        self.root = root; self.defaults = defaults; self.storage = storage; self.whistle = Mutex(whistle)
        self.physicalMemory = physicalMemory; self.availableMemory = availableMemory; self.platform = platform
        parakeetCapable = parakeetLinked && SpeechCapability.parakeetCapable(physicalMemory: physicalMemory)
        cohereCapable = cohereLinked && SpeechCapability.cohereCapable(physicalMemory: physicalMemory)
        self.installed = installed ?? { ModelCatalog.parakeet.ready(in: root) }
        self.verified = verified ?? { ModelVerifier.shared.isChecked(ModelCatalog.parakeet, in: root) }
        self.verify = verify ?? { try ModelVerifier.shared.verify(ModelCatalog.parakeet, in: root) }
        self.cohereInstalled = cohereInstalled ?? { ModelCatalog.cohereNano.ready(in: root) }
        self.cohereVerified = cohereVerified ?? { ModelVerifier.shared.isChecked(ModelCatalog.cohereNano, in: root) }
        self.verifyCohere = verifyCohere ?? { try ModelVerifier.shared.verify(ModelCatalog.cohereNano, in: root) }
        self.cohereInstaller = cohereInstaller
        preference = defaults.string(forKey: Key.preference).flatMap(SpeechModelPreference.init(rawValue:)) ?? .automatic
        if defaults.string(forKey: Key.preference) == nil && defaults.bool(forKey: InternalWhistle.preference) {
            preference = .whistle // Preserve the earlier beta's explicit opt-in, not its off-by-default state.
        }
        suggestion = defaults.data(forKey: Key.suggestion).flatMap { try? JSONDecoder().decode(ParakeetSuggestionState.self, from: $0) } ?? .init()
        if defaults.object(forKey: Key.legacyCohereFinalProfile) != nil {
            defaults.removeObject(forKey: Key.legacyCohereFinalProfile)
        }
        let initial = preference
        selection.withLock {
            $0.preference = initial
        }
    }

    nonisolated var whistleCapability: WhistleCapability { whistle.withLock { $0 } }
    func verifyBundledSpeech() async {
        let verified = await verifyBundle()
        whistle.withLock { $0.bundleVerified = verified }
        whistleAvailable = whistleCapability.available
        let recognizer = displayRecognizer.rawValue
        Logger(subsystem: "io.codemyriad.zirmeto", category: "WhistleBundle")
            .notice("Speech selection after bundle verification; verified=\(verified, privacy: .public) physicalMemory=\(self.physicalMemory, privacy: .public) recognizer=\(recognizer, privacy: .public)")
        onChange()
    }

    /// Rendering reads published installation facts, never file existence or free space.
    private var displayPolicy: SpeechModelPolicy {
        SpeechModelPolicy(whistleAvailable: whistleAvailable, parakeetLinked: parakeetCapable,
            physicalMemory: physicalMemory, availableMemory: availableMemory(), parakeetInstallation: installation,
            availableDiskBytes: 0, downloadPlan: ModelPlan([]),
            cohereLinked: cohereCapable, cohereInstallation: cohereInstallation)
    }

    var displayRecognizer: SpeechRecognizer { displayPolicy.recognizer(preference: preference, platform: platform) ?? .appleSpeech }
    var canChooseParakeet: Bool { installation == .verified && displayPolicy.parakeetRunnable }
    var canChooseCohere: Bool { cohereInstallation == .verified && displayPolicy.cohereRunnable }
    var cohereRunnable: Bool { displayPolicy.cohereRunnable }

    var policy: SpeechModelPolicy {
        SpeechModelPolicy(whistleAvailable: whistle.withLock { $0.available }, parakeetLinked: parakeetCapable,
            physicalMemory: physicalMemory, availableMemory: availableMemory(), parakeetInstallation: effectiveInstallation(installation),
            availableDiskBytes: storage.availableBytes(at: root), downloadPlan: ModelPlan.of(root: root, speech: ModelCatalog.parakeet),
            cohereLinked: cohereCapable, cohereInstallation: effectiveCohereInstallation(cohereInstallation))
    }

    nonisolated func selectedRecognizer() -> SpeechRecognizer {
        var current = selection.withLock { $0 }
        current.installation = effectiveInstallation(current.installation)
        current.cohereInstallation = effectiveCohereInstallation(current.cohereInstallation)
        let facts = SpeechModelPolicy(whistleAvailable: whistle.withLock { $0.available }, parakeetLinked: parakeetCapable,
            physicalMemory: physicalMemory, availableMemory: availableMemory(), parakeetInstallation: current.installation,
            availableDiskBytes: 0, downloadPlan: ModelPlan([]),
            cohereLinked: cohereCapable, cohereInstallation: current.cohereInstallation)
        // Apple remains a candidate whose adapter checks live hardware/locale eligibility before queue admission. Where
        // nothing can run, the Apple identity reaches the unavailable candidate, which refuses the job.
        return facts.recognizer(preference: current.preference, platform: platform) ?? .appleSpeech
    }

    nonisolated private func effectiveInstallation(_ published: ParakeetInstallation) -> ParakeetInstallation {
        if installed() && verified() { return .verified }
        return published == .verified ? .missing : published
    }

    nonisolated private func effectiveCohereInstallation(_ published: ParakeetInstallation) -> ParakeetInstallation {
        if cohereInstalled() && cohereVerified() { return .verified }
        return published == .verified ? .missing : published
    }

    func choose(_ recognizer: SpeechRecognizer) {
        let allowed = (recognizer == .whistle && whistle.withLock({ $0.available }))
            || (recognizer == .parakeet && canChooseParakeet)
            || (recognizer == .cohereNano && canChooseCohere)
        guard allowed else { return }
        let previous = preference
        switch recognizer {
        case .whistle: preference = .whistle
        case .parakeet: preference = .parakeet
        case .cohereNano: preference = .cohereNano
        case .appleSpeech: return
        }
        guard previous != preference else { return }
        defaults.set(preference.rawValue, forKey: Key.preference)
        let value = preference
        selection.withLock { $0.preference = value }
        updatePromotion()
        onChange()
    }

    /// Removes the downloaded Parakeet Ultra files off-main, resets an explicit Parakeet preference, and publishes
    /// `.missing`. Returns `true` only when Parakeet was in use and Whistle is supported on this device (`D117`, `D85`).
    @discardableResult
    func removeParakeet(verifier: ModelVerifier = .shared,
                        remove: (@Sendable (URL, ModelVerifier) async throws -> Void)? = nil) async throws -> Bool {
        let wasInUse = displayRecognizer == .parakeet
        installationRevision += 1
        if let remove {
            try await remove(root, verifier)
        } else {
            try await ModelRepository.removeParakeet(in: root, verifier: verifier)
        }
        if preference == .parakeet {
            preference = .automatic
            defaults.set(preference.rawValue, forKey: Key.preference)
            selection.withLock { $0.preference = .automatic }
        }
        publish(.missing)
        return wasInUse && whistleAvailable
    }

    /// Removes the downloaded Cohere Transcribe 2 Nano files off-main, resets an explicit Cohere preference, and
    /// publishes `.missing` (`D117`, `D-1340`). Returns `true` only when Cohere was in use and Whistle is available.
    @discardableResult
    func removeCohereNano(verifier: ModelVerifier = .shared,
                          remove: (@Sendable (URL, ModelVerifier) async throws -> Void)? = nil) async throws -> Bool {
        let wasInUse = displayRecognizer == .cohereNano
        cohereInstallationRevision += 1
        if let remove {
            try await remove(root, verifier)
        } else {
            let root = root
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                DispatchQueue.global(qos: .utility).async {
                    do {
                        try ModelRepository.removeModels([ModelCatalog.cohereNano], in: root, verifier: verifier)
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
        if preference == .cohereNano {
            preference = .automatic
            defaults.set(preference.rawValue, forKey: Key.preference)
            selection.withLock { $0.preference = .automatic }
        }
        publishCohere(.missing)
        return wasInUse && whistleAvailable
    }

    func downloadCohereNano() {
        guard cohereCapable, let cohereInstaller else { return }
        cohereInstaller.start()
    }

    func cancelCohereNanoDownload() {
        cohereInstaller?.cancel()
    }

    func cohereInstallChanged(_ state: CohereNanoInstall.State) {
        let wasInstalling = isCohereInstalling(cohereInstallState)
        cohereInstallState = state
        let nowInstalling = isCohereInstalling(state)
        if wasInstalling != nowInstalling { cohereInstallationRevision += 1 }
        if nowInstalling {
            if cohereInstallation != .verified { publishCohere(.installing) }
        } else if case .idle = state {
            refreshCohere()
        } else if wasInstalling {
            refreshCohere()
        }
    }

    private func isCohereInstalling(_ state: CohereNanoInstall.State) -> Bool {
        switch state {
        case .downloading, .verifying: true
        case .idle, .failed: false
        }
    }

    func shows(_ placement: ParakeetSuggestionPlacement) -> Bool {
        if placement == .afterWhistle && afterWhistleVisible {
            return !suggestion.dismissed && policy.canSuggestParakeet
        }
        return suggestion.shows(placement, policy: policy)
    }
    func markAfterWhistleShown() {
        afterWhistleVisible = true
        suggestion.markAfterWhistlePresented()
        saveSuggestion()
    }
    func hideAfterWhistle() { afterWhistleVisible = false }
    func dismissSuggestion() {
        suggestion.dismiss()
        saveSuggestion()
    }
    func requestDownload() { if policy.canSuggestParakeet { onDownload() } }
    func markPromotionShown() { defaults.set(true, forKey: Key.announced) }
    func dismissPromotion() { promotionVisible = false; markPromotionShown() }

    func completed(_ job: Job, outcome: JobOutcome) {
        guard let recognizer = job.recognizer.flatMap(SpeechRecognizer.init(rawValue:)) else { return }
        let succeeded: Bool
        if case .done = outcome { succeeded = true } else { succeeded = false }
        suggestion.completed(recognizer: recognizer, kind: job.kind, succeeded: succeeded)
        saveSuggestion()
    }

    func diagnostics(base: TranscriptionJob.Diagnostics?) -> TranscriptionJob.Diagnostics {
        .init(started: { base?.started($0) }, finished: { [weak self] job, outcome in
            base?.finished(job, outcome)
            Task { @MainActor [weak self] in self?.completed(job, outcome: outcome) }
        })
    }

    func installerChanged(_ status: PinnedModelInstaller.Status) {
        let wasParakeetInstalling = speechInstalling
        let wasCohereInstalling = isCohereInstalling(cohereInstallState)
        if case .installing(let parts, let progress, _, let speech) = status, parts.contains(.speech) {
            if speech == ModelCatalog.cohereNano {
                speechInstalling = false
                parakeetInstallPercent = nil
                if !wasCohereInstalling { cohereInstallationRevision += 1 }
                if let progress {
                    cohereInstallState = progress.verifying ? .verifying : .downloading(percent: progress.percent)
                } else {
                    cohereInstallState = .downloading(percent: 0)
                }
                if cohereInstallation != .verified { publishCohere(.installing) }
            } else {
                speechInstalling = true
                if let progress {
                    parakeetInstallPercent = progress.verifying ? 100 : progress.percent
                } else {
                    parakeetInstallPercent = 0
                }
                if !wasParakeetInstalling { installationRevision += 1 }
                if installation != .verified { publish(.installing) }
            }
        } else {
            speechInstalling = false
            parakeetInstallPercent = nil
            if wasParakeetInstalling { installationRevision += 1 }
            if wasCohereInstalling {
                cohereInstallationRevision += 1
                cohereInstallState = .idle
            }
            if case .idle = status {
                refresh()
            } else if wasParakeetInstalling || wasCohereInstalling {
                refresh()
            }
        }
    }

    /// Resolve installed-model verification before releasing cold-start queue/recording/import admission.
    /// The verifier still runs on its utility worker; awaiting this task does not block the main actor.
    func verifyInstalledSpeech() async {
        refresh()
        if preference == .whistle && whistleCapability.available { return }
        await settleVerification()
    }

    /// Read file facts off-main before changing the displayed state. Only unchecked files need a checking state;
    /// routine refreshes preserve the installed choice, its one-time promotion and an active download's progress.
    func refresh() {
        refreshCohere()
        guard verificationTask == nil, !speechInstalling else { return }
        guard parakeetCapable else { publish(.missing); return }
        let verify = verify, installed = installed, verified = verified
        let revision = installationRevision
        verificationTask = Task { [weak self] in
            let precheck = await Self.fileWork {
                guard installed() else { return .missing }
                return verified() ? .verified : .checking
            }
            guard let self else { return }
            defer {
                self.verificationTask = nil
                // An install that began/ended during this read supersedes it. Once idle, read the new files.
                if revision != self.installationRevision { self.refresh() }
            }
            guard revision == self.installationRevision, !self.speechInstalling else { return }
            guard precheck == .checking else { self.publish(precheck); return }
            self.publish(.checking)
            let result = await Self.fileWork {
                do {
                    _ = try verify()
                    return installed() && verified() ? .verified : .missing
                } catch {
                    return installed() && verified() ? .verified : .unavailable
                }
            }
            guard revision == self.installationRevision, !self.speechInstalling else { return }
            self.publish(result)
        }
    }

    nonisolated private static func fileWork(_ work: @escaping @Sendable () -> ParakeetInstallation) async -> ParakeetInstallation {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { continuation.resume(returning: work()) }
        }
    }

    func refreshCohere() {
        guard cohereVerificationTask == nil, !isCohereInstalling(cohereInstallState) else { return }
        guard cohereCapable else {
            if cohereInstallation != .missing { publishCohere(.missing) }
            return
        }
        let verify = verifyCohere, installed = cohereInstalled, verified = cohereVerified
        let revision = cohereInstallationRevision
        cohereVerificationTask = Task { [weak self] in
            let precheck = await Self.fileWork {
                guard installed() else { return .missing }
                return verified() ? .verified : .checking
            }
            guard let self else { return }
            defer {
                self.cohereVerificationTask = nil
                if revision != self.cohereInstallationRevision { self.refreshCohere() }
            }
            guard revision == self.cohereInstallationRevision, !self.isCohereInstalling(self.cohereInstallState) else { return }
            guard precheck == .checking else { self.publishCohere(precheck); return }
            self.publishCohere(.checking)
            let result = await Self.fileWork {
                do {
                    _ = try verify()
                    return installed() && verified() ? .verified : .missing
                } catch {
                    return installed() && verified() ? .verified : .unavailable
                }
            }
            guard revision == self.cohereInstallationRevision, !self.isCohereInstalling(self.cohereInstallState) else { return }
            self.publishCohere(result)
        }
    }

    /// Includes a replacement verification when an install superseded an earlier precheck.
    func settleVerification() async {
        while let verificationTask { await verificationTask.value }
        while let cohereVerificationTask { await cohereVerificationTask.value }
    }

    private func publish(_ value: ParakeetInstallation) {
        installation = value
        selection.withLock { $0.installation = value }
        updatePromotion()
        onChange()
    }

    private func publishCohere(_ value: ParakeetInstallation) {
        guard cohereInstallation != value else { return }
        cohereInstallation = value
        selection.withLock { $0.cohereInstallation = value }
        onChange()
    }

    private func updatePromotion() {
        if installation == .verified && preference != .whistle && preference != .cohereNano && !defaults.bool(forKey: Key.announced) {
            promotionVisible = true
        } else if installation != .verified || preference == .whistle || preference == .cohereNano { promotionVisible = false }
    }
    private func saveSuggestion() { defaults.set(try? JSONEncoder().encode(suggestion), forKey: Key.suggestion) }
}
