import Foundation
import Observation
import ZirmetoEngine
import ZirmetoNotebook

/// Hashes the optional models one at a time on a queue of its own low priority: a transcription may run meanwhile, and
/// a waiting screen must not raise it. `run` joins the queue without leaving the caller's actor, so checks started from
/// the main actor run in the order they were started.
enum OptionalModelCheck {
    private static let queue = DispatchQueue(label: "io.codemyriad.zirmeto.optional-model-check", qos: .utility)

    static func run(isolation: isolated (any Actor)? = #isolation, _ verify: @escaping @Sendable () throws -> Bool) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            queue.async(qos: .utility) { continuation.resume(returning: (try? verify()) ?? false) }
        }
    }
}

/// Live installation, download, verification and removal state for the optional on-device Semantic Search model
/// (`embeddinggemma-2-text-int8`, D119.1 / D-1398). Disk hashing and deletion always stay off the main actor.
@MainActor @Observable final class SemanticSearchModelStore {
    enum Installation: Hashable, Sendable {
        case missing
        case checking
        case verified
        case unavailable
    }

    @ObservationIgnored private let root: URL
    @ObservationIgnored private let verifier: ModelVerifier
    @ObservationIgnored private let installed: @Sendable () -> Bool
    @ObservationIgnored private let verified: @Sendable () -> Bool
    @ObservationIgnored private let verify: @Sendable () throws -> Bool
    @ObservationIgnored private let installer: SemanticSearchInstall?
    @ObservationIgnored private let removeAction: @Sendable (URL, ModelVerifier) async throws -> Void
    @ObservationIgnored private var verificationTask: Task<Void, Never>?
    @ObservationIgnored private var installationRevision = 0
    @ObservationIgnored var onModelReady: @Sendable () async -> Void = {}
    @ObservationIgnored var onBeforeRemove: @Sendable () async -> Void = {}
    @ObservationIgnored var onAfterRemove: @Sendable (Bool) async -> Void = { _ in }

    private(set) var installation: Installation = .missing
    private(set) var installState: SemanticSearchInstall.State = .idle
    private(set) var isRemoving = false
    private(set) var removeFailed = false

    init(
        root: URL,
        verifier: ModelVerifier = .shared,
        installed: (@Sendable () -> Bool)? = nil,
        verified: (@Sendable () -> Bool)? = nil,
        verify: (@Sendable () throws -> Bool)? = nil,
        installer: SemanticSearchInstall? = nil,
        removeAction: @escaping @Sendable (URL, ModelVerifier) async throws -> Void = { root, verifier in
            try await ModelRepository.removeModel(ModelCatalog.semanticSearch, in: root, verifier: verifier)
        }
    ) {
        self.root = root
        self.verifier = verifier
        self.installed = installed ?? { ModelCatalog.semanticSearch.ready(in: root) }
        self.verified = verified ?? { verifier.isChecked(ModelCatalog.semanticSearch, in: root) }
        self.verify = verify ?? { try verifier.verify(ModelCatalog.semanticSearch, in: root) }
        self.installer = installer
        self.removeAction = removeAction
    }

    var isInstalled: Bool { installation == .verified }

    var isDownloading: Bool {
        if case .downloading = installState { return true }
        return false
    }

    var isVerifying: Bool {
        if case .verifying = installState { return true }
        return installation == .checking
    }

    var canDownload: Bool {
        guard installer != nil, !isInstalled, !isRemoving else { return false }
        switch installState {
        case .idle, .failed:
            return installation != .checking
        case .downloading, .verifying:
            return false
        }
    }

    var canCancel: Bool {
        isDownloading && !isRemoving
    }

    var canRemove: Bool {
        isInstalled && !isRemoving && installState == .idle
    }

    var rowStatus: ModelRowStatus {
        switch installState {
        case .downloading(let percent):
            return .downloading(percent: percent)
        case .verifying:
            return .checking
        case .failed:
            return .failed
        case .idle:
            switch installation {
            case .verified: return .ready
            case .checking: return .checking
            case .unavailable: return .failed
            case .missing: return .notDownloaded
            }
        }
    }

    var errorMessage: String? {
        if removeFailed {
            return SemanticSearchCopy.removeFailed
        }
        if case .failed(let failure) = installState {
            return Self.errorMessage(for: failure)
        }
        if installation == .unavailable {
            return SemanticSearchCopy.downloadFailed
        }
        return nil
    }

    static func errorMessage(for failure: SemanticSearchInstall.Failure) -> String {
        switch failure {
        case .offline:
            return SemanticSearchCopy.downloadOffline
        case .timedOut:
            return SemanticSearchCopy.downloadTimedOut
        case .noSpace:
            return SemanticSearchCopy.downloadNoSpace
        case .failed:
            return SemanticSearchCopy.downloadFailed
        }
    }

    /// Re-checks on-disk readiness and kicks off background SHA-256 verification if needed.
    func refresh() {
        let onDisk = installed()
        if !onDisk {
            verificationTask?.cancel()
            verificationTask = nil
            installationRevision &+= 1
            installation = .missing
            return
        }
        if verified() {
            verificationTask?.cancel()
            verificationTask = nil
            installationRevision &+= 1
            let wasVerified = installation == .verified
            installation = .verified
            if !wasVerified {
                let notify = onModelReady
                Task { await notify() }
            }
            return
        }
        if verificationTask != nil, installation == .checking { return }
        verificationTask?.cancel()
        installationRevision &+= 1
        let revision = installationRevision
        installation = .checking
        let verify = self.verify
        verificationTask = Task { [weak self] in
            let ok = await OptionalModelCheck.run(verify)
            guard let self, !Task.isCancelled, self.installationRevision == revision else { return }
            self.verificationTask = nil
            self.installation = ok ? .verified : .unavailable
            if ok {
                let notify = self.onModelReady
                Task { await notify() }
            }
        }
    }

    /// Awaits any in-flight background verification before Settings publishes its loaded marker.
    func settleVerification() async {
        await verificationTask?.value
    }

    func download() {
        guard canDownload, let installer else { return }
        removeFailed = false
        installer.start()
    }

    func cancelDownload() {
        installer?.cancel()
    }

    func applyInstallState(_ state: SemanticSearchInstall.State) {
        installState = state
        if state == .idle {
            refresh()
        }
    }

    @discardableResult
    func remove() async -> Bool {
        guard canRemove else { return false }
        isRemoving = true
        removeFailed = false
        verificationTask?.cancel()
        verificationTask = nil
        installationRevision &+= 1

        await onBeforeRemove()
        var succeeded = false
        do {
            try await removeAction(root, verifier)
            succeeded = true
        } catch {
            removeFailed = true
        }
        await onAfterRemove(succeeded)
        isRemoving = false
        if succeeded {
            installation = .missing
            installState = .idle
        } else {
            refresh()
        }
        return succeeded
    }
}
