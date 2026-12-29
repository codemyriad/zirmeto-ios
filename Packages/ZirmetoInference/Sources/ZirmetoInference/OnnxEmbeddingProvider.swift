import CEmbeddingORT
import ZirmetoEngine
import ZirmetoNotebook
import Foundation
import Synchronization

/// Locates a verified installed `embeddinggemma-2-text-int8` revision under
/// `modelsRoot/models/embeddinggemma-2-text-int8/<rev>/` (D119.1).
///
/// Requires `model_quantized.onnx`, external weights `model_quantized.onnx_data`, `tokenizer.model`, and `NOTICE.txt`
/// in the same revision directory. Until installed, `locate()` returns `nil` and search runs in local lexical-only mode.
public struct EmbeddingModelLocator: Sendable {
    public struct InstalledModel: Equatable, Sendable {
        public let revision: String
        public let modelPath: String
        public let tokenizerURL: URL

        public init(revision: String, modelPath: String, tokenizerURL: URL) {
            self.revision = revision
            self.modelPath = modelPath
            self.tokenizerURL = tokenizerURL
        }
    }

    public let modelsRoot: URL
    public let distID: String
    private let isVerified: @Sendable (String) -> Bool

    /// `isVerified` tells whether a revision's files were checked; the others read as not installed.
    public init(modelsRoot: URL, distID: String = SemanticSearchContract.mobileModelDistID,
                isVerified: @escaping @Sendable (_ revision: String) -> Bool = { _ in true }) {
        self.modelsRoot = modelsRoot
        self.distID = distID
        self.isVerified = isVerified
    }

    public func locate() -> InstalledModel? {
        let base = modelsRoot
            .appendingPathComponent(ModelDescriptor.modelsDirectory, isDirectory: true)
            .appendingPathComponent(distID, isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: base,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        // Pick the lexicographically highest complete revision directory (64-char hex source_sha256).
        let sorted = entries.sorted { SemanticSearchContract.utf8LessThan($1.lastPathComponent, $0.lastPathComponent) }
        for dir in sorted {
            let revision = dir.lastPathComponent
            guard revision.count == 64,
                  revision.allSatisfy({ $0.isHexDigit }),
                  isVerified(revision) else { continue }
            let tokenizer = dir.appendingPathComponent("tokenizer.model")
            let notice = dir.appendingPathComponent(ModelDescriptor.noticeFile)
            let modelURL = dir.appendingPathComponent("model_quantized.onnx")
            let weightsURL = dir.appendingPathComponent("model_quantized.onnx_data")
            guard FileManager.default.fileExists(atPath: tokenizer.path),
                  FileManager.default.fileExists(atPath: notice.path),
                  FileManager.default.fileExists(atPath: modelURL.path),
                  FileManager.default.fileExists(atPath: weightsURL.path) else {
                continue
            }
            return InstalledModel(revision: revision, modelPath: modelURL.path, tokenizerURL: tokenizer)
        }
        return nil
    }
}

/// ONNX Runtime 1.27.1 batch-size-1 `EmbeddingGemma 2` (`int8`, D119.1) provider running on a dedicated inference thread.
public final class OnnxEmbeddingProvider: TextEmbeddingProvider, Sendable {
    public enum ProviderError: Error, LocalizedError, Sendable {
        case sessionCreationFailed(String)
        case inferenceFailed(String)

        public var errorDescription: String? {
            switch self {
            case .sessionCreationFailed(let msg): "Embedding session creation failed: \(msg)"
            case .inferenceFailed(let msg): "Embedding inference failed: \(msg)"
            }
        }
    }

    private final class SessionBox: @unchecked Sendable {
        var tokenizerRevision: String?
        var tokenizer: SentencePieceTokenizer?
        var embedderRevision: String?
        var embedder: OpaquePointer?

        func release() {
            if let embedder {
                zirmeto_embedder_destroy(embedder)
                self.embedder = nil
            }
            embedderRevision = nil
            tokenizer = nil
            tokenizerRevision = nil
        }

        deinit {
            release()
        }
    }

    private let locator: EmbeddingModelLocator
    private let loadTokenizer: @Sendable (URL) throws -> SentencePieceTokenizer
    private let thread = InferenceThread(name: "Zirmeto embedding")
    private let box = SessionBox()

    public init(modelsRoot: URL, isVerified: @escaping @Sendable (_ revision: String) -> Bool) {
        self.locator = EmbeddingModelLocator(modelsRoot: modelsRoot, isVerified: isVerified)
        self.loadTokenizer = { try SentencePieceTokenizer(contentsOf: $0) }
    }

    public init(locator: EmbeddingModelLocator) {
        self.locator = locator
        self.loadTokenizer = { try SentencePieceTokenizer(contentsOf: $0) }
    }

    init(
        locator: EmbeddingModelLocator,
        loadTokenizer: @escaping @Sendable (URL) throws -> SentencePieceTokenizer
    ) {
        self.locator = locator
        self.loadTokenizer = loadTokenizer
    }

    public func modelRevision() async -> String? {
        guard zirmeto_embedder_runtime_available() != 0 else { return nil }
        return locator.locate()?.revision
    }

    public func passageTokenCount(_ passage: String) async -> Int {
        guard let installed = locator.locate() else {
            return fallbackTokenCount(passage)
        }
        let count = try? await thread.run { [box, loadTokenizer] in
            if box.tokenizerRevision != installed.revision || box.tokenizer == nil {
                box.tokenizer = try loadTokenizer(installed.tokenizerURL)
                box.tokenizerRevision = installed.revision
            }
            return box.tokenizer?.passageTokenCount(passage) ?? Self.fallbackTokenCountStatic(passage)
        }
        return count ?? fallbackTokenCount(passage)
    }

    public func embedPassage(_ passage: String) async throws -> [Int8]? {
        guard zirmeto_embedder_runtime_available() != 0,
              let installed = locator.locate() else { return nil }
        return try await thread.run { [box, loadTokenizer] in
            try Self.ensureLoaded(box: box, installed: installed, loadTokenizer: loadTokenizer)
            guard let tokenizer = box.tokenizer, let embedder = box.embedder else { return nil }
            let ids = tokenizer.encodePassage(passage)
            guard ids.count <= SemanticSearchContract.maxInputTokens else { return nil }
            return try Self.runAndQuantize(embedder: embedder, inputIDs: ids)
        }
    }

    public func embedQuery(_ query: String) async throws -> [Int8]? {
        guard zirmeto_embedder_runtime_available() != 0,
              let installed = locator.locate() else { return nil }
        return try await thread.run { [box, loadTokenizer] in
            try Self.ensureLoaded(box: box, installed: installed, loadTokenizer: loadTokenizer)
            guard let tokenizer = box.tokenizer, let embedder = box.embedder else { return nil }
            guard let ids = tokenizer.encodeQuery(query) else { return nil }
            return try Self.runAndQuantize(embedder: embedder, inputIDs: ids)
        }
    }

    public func unload() async {
        _ = try? await thread.run { [box] in
            box.release()
        }
    }

    private func fallbackTokenCount(_ passage: String) -> Int {
        Self.fallbackTokenCountStatic(passage)
    }

    private static func fallbackTokenCountStatic(_ passage: String) -> Int {
        // Conservative estimate when SentencePiece tokenizer is not installed (BOS + EOS + prefix + words).
        let words = passage.split(separator: " ").count
        return 2 + 8 + words
    }

    private static func ensureLoaded(
        box: SessionBox,
        installed: EmbeddingModelLocator.InstalledModel,
        loadTokenizer: @Sendable (URL) throws -> SentencePieceTokenizer
    ) throws {
        if box.embedderRevision == installed.revision, box.embedder != nil,
           box.tokenizerRevision == installed.revision, box.tokenizer != nil {
            return
        }
        if let embedder = box.embedder {
            zirmeto_embedder_destroy(embedder)
            box.embedder = nil
        }
        box.embedderRevision = nil

        let tokenizer: SentencePieceTokenizer
        if box.tokenizerRevision == installed.revision, let existing = box.tokenizer {
            tokenizer = existing
        } else {
            tokenizer = try loadTokenizer(installed.tokenizerURL)
            box.tokenizer = tokenizer
            box.tokenizerRevision = installed.revision
        }

        var errBuf = [CChar](repeating: 0, count: 512)
        guard let embedder = installed.modelPath.withCString({ path in
            zirmeto_embedder_create(path, &errBuf, errBuf.count)
        }) else {
            let message = errBuf.withUnsafeBufferPointer { buf in
                String(cString: buf.baseAddress!)
            }
            throw ProviderError.sessionCreationFailed(message)
        }
        box.embedderRevision = installed.revision
        box.embedder = embedder
    }

    private static func runAndQuantize(embedder: OpaquePointer, inputIDs: [Int64]) throws -> [Int8]? {
        guard !inputIDs.isEmpty, inputIDs.count <= SemanticSearchContract.maxInputTokens else { return nil }
        // Mask padding (pad=0) from inference per contract/SEMANTIC-SEARCH.md.
        let attentionMask: [Int64] = inputIDs.map { $0 == SemanticSearchContract.padTokenID ? 0 : 1 }
        var output = [Float](repeating: 0, count: SemanticSearchContract.fullDimension)
        var errBuf = [CChar](repeating: 0, count: 512)

        let ok: Int32 = inputIDs.withUnsafeBufferPointer { idsPtr in
            attentionMask.withUnsafeBufferPointer { maskPtr in
                output.withUnsafeMutableBufferPointer { outPtr in
                    zirmeto_embedder_run(
                        embedder,
                        idsPtr.baseAddress!,
                        maskPtr.baseAddress!,
                        inputIDs.count,
                        outPtr.baseAddress!,
                        &errBuf,
                        errBuf.count
                    )
                }
            }
        }
        guard ok != 0 else {
            let message = errBuf.withUnsafeBufferPointer { buf in
                String(cString: buf.baseAddress!)
            }
            throw ProviderError.inferenceFailed(message)
        }
        return SemanticVectorMath.quantize(output)
    }
}
