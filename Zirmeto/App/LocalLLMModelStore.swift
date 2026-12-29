import Foundation
import Observation
import ZirmetoEngine
import ZirmetoNotebook

/// Live installation, download, verification and removal state for the optional on-device local LLM GGUF model
/// (`qwen3.5-0.8b-q4_k_m`, D-1530 / D-1494). Disk hashing and deletion always stay off the main actor.
@MainActor @Observable final class LocalLLMModelStore {
    enum Installation: Hashable, Sendable {
        case missing
        case checking
        case verified
        case unavailable
    }

    @ObservationIgnored let model: ModelDescriptor
    @ObservationIgnored private let root: URL
    @ObservationIgnored private let verifier: ModelVerifier
    @ObservationIgnored private let installed: @Sendable () -> Bool
    @ObservationIgnored private let verified: @Sendable () -> Bool
    @ObservationIgnored private let verify: @Sendable () throws -> Bool
    @ObservationIgnored private let installer: LocalLLMModelInstall?
    @ObservationIgnored private let removeAction: @Sendable (URL, ModelVerifier) async throws -> Void
    @ObservationIgnored private var verificationTask: Task<Void, Never>?
    @ObservationIgnored private var installationRevision = 0
    @ObservationIgnored var onModelReady: @Sendable () async -> Void = {}
    @ObservationIgnored var onBeforeRemove: @Sendable () async -> Void = {}
    @ObservationIgnored var onAfterRemove: @Sendable (Bool) async -> Void = { _ in }

    private(set) var installation: Installation = .missing
    private(set) var installState: LocalLLMModelInstall.State = .idle
    private(set) var isRemoving = false
    private(set) var removeFailed = false

    init(
        model: ModelDescriptor = ModelCatalog.titleRefinement,
        root: URL,
        verifier: ModelVerifier = .shared,
        installed: (@Sendable () -> Bool)? = nil,
        verified: (@Sendable () -> Bool)? = nil,
        verify: (@Sendable () throws -> Bool)? = nil,
        installer: LocalLLMModelInstall? = nil,
        removeAction: (@Sendable (URL, ModelVerifier) async throws -> Void)? = nil
    ) {
        self.model = model
        self.root = root
        self.verifier = verifier
        self.installed = installed ?? { model.ready(in: root) }
        self.verified = verified ?? { verifier.isChecked(model, in: root) }
        self.verify = verify ?? { try verifier.verify(model, in: root) }
        self.installer = installer
        self.removeAction = removeAction ?? { root, verifier in
            try await ModelRepository.removeModel(model, in: root, verifier: verifier)
        }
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

    static func errorMessage(for failure: LocalLLMModelInstall.Failure) -> String {
        switch failure {
        case .offline: SemanticSearchCopy.downloadOffline
        case .timedOut: SemanticSearchCopy.downloadTimedOut
        case .noSpace: SummaryCopy.insufficientDisk
        case .failed: SemanticSearchCopy.downloadFailed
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

    func settleVerification() async {
        await verificationTask?.value
    }

    func updateInstallState(_ next: LocalLLMModelInstall.State) {
        installState = next
        if next == .idle {
            refresh()
        }
    }

    func download() {
        guard canDownload, let installer else { return }
        removeFailed = false
        installer.start()
    }

    func cancelDownload() {
        guard canCancel, let installer else { return }
        installer.cancel()
        installState = .idle
    }

    @discardableResult
    func remove() async -> Bool {
        guard canRemove else { return false }
        isRemoving = true
        removeFailed = false
        await onBeforeRemove()
        let root = self.root
        let verifier = self.verifier
        let action = self.removeAction
        let succeeded: Bool = await Task.detached(priority: .utility) {
            do {
                try await action(root, verifier)
                return true
            } catch {
                return false
            }
        }.value
        isRemoving = false
        if succeeded {
            installation = .missing
            installState = .idle
        } else {
            removeFailed = true
        }
        await onAfterRemove(succeeded)
        refresh()
        return succeeded
    }
}
