import Foundation
import os
import Synchronization
import ZirmetoNotebook

/// The check of an installed model before use.
///
/// - The private installer checks every byte before publishing a revision by rename. For the two pinned speech
///   models we trust that publication across launches and check paths, file sizes and the notice on each use.
///   A same-size edit after publication will go undetected.
/// - Other models and external model roots retain their first-use SHA-256 check per process (D16 §4).
/// - An install that just published the revision has hashed every file (`ArtifactFetcher`), so it counts as checked
///   (`markVerified`).
/// - A digest mismatch retires the whole revision (renamed, then deleted, so no half of it is read as a model) and
///   `verify` returns false: the model reads as not installed.
/// - Hashing stops between blocks once `cancelled` is true. The caller runs it off the Swift cooperative pool.
public final class ModelVerifier: Sendable {
    /// Hashes a file: its hex SHA-256, checking `cancelled` between blocks and passing the bytes read to `onBytes`.
    public typealias Digest = @Sendable (URL, _ cancelled: () -> Bool, _ onBytes: (Int64) -> Void) throws -> String

    /// The process's verifier: a session is the life of the process.
    public static let shared = ModelVerifier()

    private struct CheckedModel: Hashable, Sendable {
        let root: String
        let model: ModelDescriptor
    }

    private let checked = Mutex<Set<CheckedModel>>([])
    private let appModelRoot: URL
    private let digest: Digest

    public convenience init(digest: @escaping Digest = { file, cancelled, onBytes in
        try ArtifactFetcher.digest(file, onBytes: onBytes, cancelled: cancelled)
    }) {
        self.init(appModelRoot: ModelCatalog.defaultRoot, digest: digest)
    }

    init(appModelRoot: URL, digest: @escaping Digest) {
        self.appModelRoot = appModelRoot
        self.digest = digest
    }

    private static func key(_ model: ModelDescriptor, _ root: URL) -> CheckedModel {
        CheckedModel(root: root.standardizedFileURL.path, model: model)
    }

    /// Whether `model` under `root` was checked, or installed, in this session.
    public func isChecked(_ model: ModelDescriptor, in root: URL) -> Bool {
        checked.withLock { $0.contains(Self.key(model, root)) }
    }

    /// Records that every file of `model` under `root` was just checked, as an install does.
    public func markVerified(_ model: ModelDescriptor, in root: URL) {
        guard model.ready(in: root) else { return }
        recordCheck(model, in: root)
    }

    private func recordCheck(_ model: ModelDescriptor, in root: URL) {
        _ = checked.withLock { $0.insert(Self.key(model, root)) }
        retireReplacedParakeet(afterVerifying: model, in: root)
    }

    /// Forgets the session check for `model` under `root`, as when its files are removed.
    public func invalidate(_ model: ModelDescriptor, in root: URL) {
        _ = checked.withLock { $0.remove(Self.key(model, root)) }
    }

    /// Forgets the checks, as a new session would.
    public func reset() { checked.withLock { $0.removeAll() } }

    /// `ready` checks the regular files themselves. Also reject links in the private path to the revision before
    /// trusting those file sizes, including after this session's first check.
    private func hasPublishedPath(_ model: ModelDescriptor, in root: URL) -> Bool {
        let revision = model.directory(in: root)
        let paths = [root, root.appendingPathComponent(ModelDescriptor.modelsDirectory),
                     revision.deletingLastPathComponent(), revision]
        return paths.allSatisfy { url in
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            return attributes?[.type] as? FileAttributeType == .typeDirectory
        }
    }

    /// True when the revision passes its installation checks. `onBytes` reports cumulative bytes for checks
    /// that hash files. A cancelled check throws `CancellationError` and retires nothing.
    public func verify(_ model: ModelDescriptor, in root: URL, onBytes: (Int64) -> Void = { _ in },
                       cancelled: () -> Bool = { false }) throws -> Bool {
        let privateSpeech = root == appModelRoot && (model == ModelCatalog.cohereNano || model == ModelCatalog.parakeet)
        if privateSpeech && !hasPublishedPath(model, in: root) { return false }
        guard model.ready(in: root) else { return false }
        if cancelled() { throw CancellationError() }
        if privateSpeech {
            recordCheck(model, in: root)
            return true
        }
        if isChecked(model, in: root) {
            // A failed best-effort retirement is tried again without hashing the new files again.
            retireReplacedParakeet(afterVerifying: model, in: root)
            return true
        }
        let directory = model.directory(in: root)
        var done: Int64 = 0
        for artifact in model.artifacts {
            if cancelled() { throw CancellationError() }
            let file = directory.appendingPathComponent(artifact.name)
            let hash: String
            do {
                let before = done
                hash = try digest(file, cancelled) { onBytes(before + $0) }
            } catch let error as ModelError where error.failure == .cancelled {
                throw CancellationError()
            } catch is CancellationError {
                throw CancellationError()
            }
            if cancelled() { throw CancellationError() }
            guard hash == artifact.sha256 else {
                Self.log("\(model.pin): \(artifact.name) does not match its pin; the revision is removed")
                try? ModelFiles.retire(directory)
                return false
            }
            done += artifact.size
        }
        if cancelled() { throw CancellationError() }
        markVerified(model, in: root)
        return true
    }

    /// D86: keep the old install until this exact replacement has passed its checks. Both a successful first load
    /// and a just-published download come through here. Retiring the old id is best effort: it cannot invalidate the
    /// verified replacement, and a later cached check retries it. Readiness or startup pruning alone never retires it.
    private func retireReplacedParakeet(afterVerifying model: ModelDescriptor, in root: URL) {
        guard model == ModelCatalog.parakeet, model.ready(in: root) else { return }
        let old = ModelCatalog.legacyParakeet.directory(in: root).deletingLastPathComponent()
        do {
            try ModelFiles.retire(old)
        } catch {
            ModelInstallDiagnostics.failure(model: ModelCatalog.legacyParakeet.id,
                                            stage: "retire-replaced-model", error: error)
        }
    }

    private static let logger = Logger(subsystem: "io.codemyriad.zirmeto", category: "ModelInstall")

    private static func log(_ message: String) {
        logger.debug("ModelVerifier: \(message, privacy: .private)")
    }
}
