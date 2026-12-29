import CCohereBridge
import ZirmetoEngine
import ZirmetoNotebook
import Darwin
import Foundation
import Metal
import os

public enum CohereRuntimeError: Error, Equatable, Sendable {
    /// This build or architecture does not ship the private transcribe.cpp framework.
    case unavailable
    /// The GGUF model file is missing.
    case missingModel
    /// Telemetry opt-out environment variables could not be applied.
    case privacyEnvironmentFailed
    /// `transcribe_model_load_file` or `transcribe_session_init` failed.
    case loadFailed(Int32)
    /// `transcribe_run` failed with a non-result-bearing status code.
    case runFailed(Int32)
}

/// Private bundled `transcribe.cpp` 0.6.0 (`fcdf11ce`, MIT) runtime for Cohere Transcribe 2 Nano Q4_K_M.
/// Lazy-loaded via `dlopen` from `Frameworks/ZirmetoCohereRuntime.framework/ZirmetoCohereRuntime` so app launch
/// and macOS `swift test` never link native code.
public enum CohereRuntime {
    private static let logger = Logger(subsystem: "io.codemyriad.zirmeto", category: "CohereRuntime")
    public static let frameworkName = "ZirmetoCohereRuntime.framework"
    public static let binaryName = "ZirmetoCohereRuntime"

    /// Path to the embedded private framework binary in `bundle`, or `nil` when absent.
    public static func libraryURL(in bundle: Bundle = .main) -> URL? {
        #if os(iOS) && arch(arm64)
        guard let frameworks = bundle.privateFrameworksURL else { return nil }
        let url = frameworks.appendingPathComponent(frameworkName, isDirectory: true)
            .appendingPathComponent(binaryName)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }
        return url
        #else
        return nil
        #endif
    }

    /// Whether this build bundles the private transcribe.cpp runtime on an arm64 iOS target.
    public static var isAvailable: Bool { libraryURL() != nil }

    /// Enforces `contract/MODELS.md` telemetry opt-out before loading any native engine.
    public static func ensureTelemetryDisabled() throws {
        let required = [
            ("DO_NOT_TRACK", "1"),
            ("NEEDLE_TELEMETRY", "0"),
            ("ORT_DISABLE_TELEMETRY", "1"),
        ]
        for (key, value) in required {
            guard setenv(key, value, 1) == 0 else { throw CohereRuntimeError.privacyEnvironmentFailed }
        }
    }

    /// Native recognizer factory using the bundled private framework; Silero VAD detector comes from `makeDetector`.
    public static func speech(makeDetector: @escaping @Sendable (SileroConfig) throws -> any SpeechDetecting) -> CohereSpeechRuntime {
        CohereSpeechRuntime(makeDecoder: { try CohereDecoder(config: $0) }, makeDetector: makeDetector,
                            usesGPU: { CohereDecoder.shouldUseMetal(preferred: true) })
    }
}

/// One native Cohere Transcribe 2 Nano recognizer over `CCohereBridge` (`transcribe.cpp` 0.6.0).
/// Owns its model and session and serializes `transcribe_run` calls inside the C bridge mutex.
public final class CohereDecoder: CohereDecoding, @unchecked Sendable {
    private static let logger = Logger(subsystem: "io.codemyriad.zirmeto", category: "CohereDecoder")
    private let context: OpaquePointer
    public let selectedBackend: String

    /// Nano's fast Metal matrix kernels need the same Apple7 capability that ggml checks.
    /// On older GPUs the CPU completes recognition faster. Avoid probing Metal for CPU-only jobs.
    static func shouldUseMetal(preferred: Bool, supportsMatrixMultiply: () -> Bool = {
        #if targetEnvironment(simulator)
        return false
        #else
        return MTLCreateSystemDefaultDevice()?.supportsFamily(.apple7) == true
        #endif
    }) -> Bool {
        preferred && supportsMatrixMultiply()
    }

    public init(config: CohereConfig, libraryURL: URL? = CohereRuntime.libraryURL()) throws {
        try CohereRuntime.ensureTelemetryDisabled()
        guard let libraryURL else { throw CohereRuntimeError.unavailable }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: config.model, isDirectory: &isDir), !isDir.boolValue else {
            throw CohereRuntimeError.missingModel
        }
        let preferMetal = Self.shouldUseMetal(preferred: config.preferMetal)
        var ctx: OpaquePointer?
        let status = libraryURL.path.withCString { libPath in
            config.model.withCString { modelPath in
                zirmeto_cohere_open(libPath, modelPath, config.numThreads, preferMetal, &ctx)
            }
        }
        guard status == 0, let ctx else {
            throw CohereRuntimeError.loadFailed(status)
        }
        guard let backend = zirmeto_cohere_backend(ctx).flatMap({ String(validatingCString: $0) }),
              !backend.isEmpty else {
            zirmeto_cohere_close(ctx)
            throw CohereRuntimeError.unavailable
        }
        self.selectedBackend = backend.lowercased()
        self.context = ctx
    }

    public func decode(_ samples: [Float], language: String?) throws -> CohereRecognizedWords {
        var raw = zirmeto_cohere_result()
        // Metal may autorelease objects for every passage, and one job decodes them all in one go.
        let status: Int32 = autoreleasepool {
            samples.withUnsafeBufferPointer { buffer in
                let count = Int32(buffer.count)
                if let language, !language.isEmpty {
                    return language.withCString { lang in
                        zirmeto_cohere_run(context, buffer.baseAddress, count, lang, &raw)
                    }
                } else {
                    return zirmeto_cohere_run(context, buffer.baseAddress, count, nil, &raw)
                }
            }
        }
        defer { zirmeto_cohere_result_free(&raw) }
        guard status == 0 else {
            throw CohereRuntimeError.runFailed(status)
        }
        if raw.partial {
            Self.logger.warning("Cohere decode returned partial status \(raw.status, privacy: .public); keeping partial words")
        }
        let text = raw.full_text.map { String(cString: $0) } ?? ""
        var words: [CohereRawWord] = []
        if let ptr = raw.words, raw.word_count > 0 {
            words.reserveCapacity(raw.word_count)
            for i in 0..<raw.word_count {
                let item = ptr[i]
                let wordText = item.text.map { String(cString: $0) } ?? ""
                words.append(CohereRawWord(text: wordText, startMs: item.t0_ms, endMs: item.t1_ms))
            }
        }
        return CohereRecognizedWords(text: text, words: words, partial: raw.partial)
    }

    deinit {
        zirmeto_cohere_close(context)
    }
}
