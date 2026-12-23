import CryptoKit
import Foundation
import ZirmetoEngine
import ZirmetoNotebook

public enum CohereBenchmarkEnvironmentKind: String, Codable, Equatable, Sendable {
    case physicalDevice = "physical_device"
    case simulatorSmoke = "simulator_smoke"

    public var isSimulatorSmoke: Bool { self == .simulatorSmoke }

    public var reportLabel: String {
        switch self {
        case .physicalDevice:
            return "ios-physical-device"
        case .simulatorSmoke:
            return "ios-simulator-smoke-not-device-measurement"
        }
    }
}

public enum CohereBenchmarkBackendRequest: String, Codable, Equatable, Sendable {
    case metal
    case cpu

    public var preferMetal: Bool { self == .metal }
}

public struct CohereBenchmarkPatch: Codable, Equatable, Sendable {
    public let name: String
    public let sha256: String

    public init(name: String, sha256: String) {
        self.name = name
        self.sha256 = sha256
    }
}

/// Bundled `Cohere/manifest.json` written by `scripts/bundle-cohere.py`.
public struct CohereRuntimeManifest: Codable, Equatable, Sendable {
    public let engine: String
    public let engineVersion: String
    public let engineRevision: String
    public let patches: [CohereBenchmarkPatch]
    public let target: String
    public let minimumOS: String
    public let metal: Bool

    public init(engine: String, engineVersion: String, engineRevision: String,
                patches: [CohereBenchmarkPatch], target: String, minimumOS: String, metal: Bool) {
        self.engine = engine
        self.engineVersion = engineVersion
        self.engineRevision = engineRevision
        self.patches = patches
        self.target = target
        self.minimumOS = minimumOS
        self.metal = metal
    }
}

public struct CohereBenchmarkHardware: Codable, Equatable, Sendable {
    public let environmentKind: CohereBenchmarkEnvironmentKind
    public let isSimulatorSmoke: Bool
    public let deviceModel: String
    public let osName: String
    public let osVersion: String
    public let processorCount: Int
    public let physicalMemoryBytes: UInt64

    public init(environmentKind: CohereBenchmarkEnvironmentKind,
                deviceModel: String,
                osName: String,
                osVersion: String,
                processorCount: Int,
                physicalMemoryBytes: UInt64) {
        self.environmentKind = environmentKind
        self.isSimulatorSmoke = environmentKind.isSimulatorSmoke
        self.deviceModel = deviceModel
        self.osName = osName
        self.osVersion = osVersion
        self.processorCount = processorCount
        self.physicalMemoryBytes = physicalMemoryBytes
    }
}

public struct CohereBenchmarkRuntimeInfo: Codable, Equatable, Sendable {
    public let engine: String
    public let engineVersion: String
    public let engineRevision: String
    public let runtimeTarget: String
    public let minimumOS: String
    public let metalBuilt: Bool
    public let patches: [CohereBenchmarkPatch]
    public let modelId: String
    public let modelName: String
    public let modelSha256: String
    public let language: String
    public let transcriptStyle: String
    public let timestamps: String

    public init(manifest: CohereRuntimeManifest,
                modelId: String = ModelCatalog.cohereNanoDistID,
                modelName: String = ModelCatalog.cohereNanoModel.name,
                modelSha256: String = ModelCatalog.cohereNanoRevision,
                language: String = "auto",
                transcriptStyle: String = "verbatim",
                timestamps: String = "word") {
        self.engine = manifest.engine
        self.engineVersion = manifest.engineVersion
        self.engineRevision = manifest.engineRevision
        self.runtimeTarget = manifest.target
        self.minimumOS = manifest.minimumOS
        self.metalBuilt = manifest.metal
        self.patches = manifest.patches
        self.modelId = modelId
        self.modelName = modelName
        self.modelSha256 = modelSha256
        self.language = language
        self.transcriptStyle = transcriptStyle
        self.timestamps = timestamps
    }
}

public struct CohereBenchmarkClipInput: Sendable {
    public let name: String
    public let sampleRateHz: Int
    public let samples: [Float]

    public init(name: String, sampleRateHz: Int = 16_000, samples: [Float]) {
        self.name = name
        self.sampleRateHz = sampleRateHz
        self.samples = samples
    }

    public var audioDurationMs: Double {
        guard sampleRateHz > 0 else { return 0 }
        return Double(samples.count) * 1_000.0 / Double(sampleRateHz)
    }
}

public struct CohereBenchmarkClipResult: Codable, Equatable, Sendable {
    public let name: String
    public let sampleRateHz: Int
    public let sampleCount: Int
    public let audioDurationMs: Double
    public let warmupPasses: Int
    public let measuredPasses: Int
    public let passDurationsMs: [Double]
    public let medianMs: Double
    public let wordCount: Int
    public let outputSha256: String
    public let partial: Bool
    public let stableAcrossPasses: Bool

    public init(name: String,
                sampleRateHz: Int,
                sampleCount: Int,
                audioDurationMs: Double,
                warmupPasses: Int,
                measuredPasses: Int,
                passDurationsMs: [Double],
                medianMs: Double,
                wordCount: Int,
                outputSha256: String,
                partial: Bool,
                stableAcrossPasses: Bool) {
        self.name = name
        self.sampleRateHz = sampleRateHz
        self.sampleCount = sampleCount
        self.audioDurationMs = audioDurationMs
        self.warmupPasses = warmupPasses
        self.measuredPasses = measuredPasses
        self.passDurationsMs = passDurationsMs
        self.medianMs = medianMs
        self.wordCount = wordCount
        self.outputSha256 = outputSha256
        self.partial = partial
        self.stableAcrossPasses = stableAcrossPasses
    }
}

public struct CohereBenchmarkBackendResult: Codable, Equatable, Sendable {
    public let requestedBackend: CohereBenchmarkBackendRequest
    public let actualBackend: String
    public let backendMatchedRequest: Bool
    public let requestedThreads: Int
    public let actualThreads: Int
    public let loadMs: Double
    public let clips: [CohereBenchmarkClipResult]
    public let totalAudioDurationMs: Double
    public let sumClipMedianMs: Double
    public let throughputX: Double

    public init(requestedBackend: CohereBenchmarkBackendRequest,
                actualBackend: String,
                backendMatchedRequest: Bool,
                requestedThreads: Int,
                actualThreads: Int,
                loadMs: Double,
                clips: [CohereBenchmarkClipResult],
                totalAudioDurationMs: Double,
                sumClipMedianMs: Double,
                throughputX: Double) {
        self.requestedBackend = requestedBackend
        self.actualBackend = actualBackend
        self.backendMatchedRequest = backendMatchedRequest
        self.requestedThreads = requestedThreads
        self.actualThreads = actualThreads
        self.loadMs = loadMs
        self.clips = clips
        self.totalAudioDurationMs = totalAudioDurationMs
        self.sumClipMedianMs = sumClipMedianMs
        self.throughputX = throughputX
    }
}

public struct CohereBenchmarkReport: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let label: String
    public let isSimulatorSmoke: Bool
    public let hardware: CohereBenchmarkHardware
    public let runtime: CohereBenchmarkRuntimeInfo
    public let runs: [CohereBenchmarkBackendResult]

    public init(hardware: CohereBenchmarkHardware,
                runtime: CohereBenchmarkRuntimeInfo,
                runs: [CohereBenchmarkBackendResult]) {
        self.schemaVersion = Self.currentSchemaVersion
        self.label = hardware.environmentKind.reportLabel
        self.isSimulatorSmoke = hardware.isSimulatorSmoke
        self.hardware = hardware
        self.runtime = runtime
        self.runs = runs
    }
}

public enum CohereBenchmarkError: Error, Equatable, Sendable {
    case emptyClips
    case invalidClip(String)
    case invalidWarmupPasses(Int)
    case invalidMeasuredPasses(Int)
    case invalidThreadCount(Int)
    case emptyValues
    case nonPositiveDuration(String)
    case nonPositiveMedianSum
    case unexpectedBackend(requested: CohereBenchmarkBackendRequest, actual: String)
    case emptyTranscript(clip: String)
    case emptyWords(clip: String)
    case partialOutput(clip: String)
    case unstableOutput(clip: String, pass: Int)
}

/// Pure warm-benchmark runner and reporting math for Cohere Transcribe 2 Nano.
/// Never logs or serializes transcript text or word strings; stability is checked in-memory
/// and summarized only as a canonical SHA-256 digest and word count.
public enum CohereWarmBenchmark {
    public static let defaultClipNames = ["fleurs-en.wav", "jfk.wav"]
    public static let defaultWarmupPasses = 1
    public static let minimumMeasuredPasses = 3
    public static let defaultRequestedThreads = 4

    /// Exact median of a non-empty array of finite values.
    public static func median(_ values: [Double]) throws -> Double {
        guard !values.isEmpty else { throw CohereBenchmarkError.emptyValues }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[mid - 1] + sorted[mid]) / 2.0
        }
        return sorted[mid]
    }

    /// Throughput = total audio duration / sum of per-clip medians.
    public static func throughput(totalAudioDurationMs: Double, sumClipMedianMs: Double) throws -> Double {
        guard sumClipMedianMs > 0 else { throw CohereBenchmarkError.nonPositiveMedianSum }
        return totalAudioDurationMs / sumClipMedianMs
    }

    /// Canonical SHA-256 digest over text, timed words, and partial flag. Does not expose transcript text.
    public static func outputDigest(_ output: CohereRecognizedWords) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(output)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Parses comma-separated backend list (e.g. `"metal,cpu"`, `"both"`, `"cpu"`, `"metal"`).
    public static func parseBackends(
        _ raw: String?,
        environmentKind: CohereBenchmarkEnvironmentKind
    ) throws -> [CohereBenchmarkBackendRequest] {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty {
            return environmentKind == .physicalDevice ? [.metal, .cpu] : [.cpu]
        }
        if trimmed == "both" {
            return [.metal, .cpu]
        }
        var result: [CohereBenchmarkBackendRequest] = []
        for token in trimmed.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !token.isEmpty {
            guard let backend = CohereBenchmarkBackendRequest(rawValue: token) else {
                throw CohereBenchmarkError.unexpectedBackend(requested: .cpu, actual: token)
            }
            if !result.contains(backend) {
                result.append(backend)
            }
        }
        guard !result.isEmpty else {
            return environmentKind == .physicalDevice ? [.metal, .cpu] : [.cpu]
        }
        return result
    }

    /// Measures model load separately, verifies the actual backend, then runs warm-up + measured passes per clip.
    public static func run(
        requestedBackend: CohereBenchmarkBackendRequest,
        requestedThreads: Int = defaultRequestedThreads,
        warmupPasses: Int = defaultWarmupPasses,
        measuredPasses: Int = minimumMeasuredPasses,
        requireRequestedBackend: Bool = true,
        clips: [CohereBenchmarkClipInput],
        load: (_ preferMetal: Bool, _ requestedThreads: Int32) throws -> (decoder: any CohereDecoding, actualThreads: Int),
        clock: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    ) throws -> CohereBenchmarkBackendResult {
        guard !clips.isEmpty else { throw CohereBenchmarkError.emptyClips }
        guard warmupPasses >= 1 else { throw CohereBenchmarkError.invalidWarmupPasses(warmupPasses) }
        guard measuredPasses >= minimumMeasuredPasses else {
            throw CohereBenchmarkError.invalidMeasuredPasses(measuredPasses)
        }
        guard (1...4).contains(requestedThreads) else { throw CohereBenchmarkError.invalidThreadCount(requestedThreads) }
        for clip in clips {
            guard !clip.name.isEmpty, clip.sampleRateHz > 0, !clip.samples.isEmpty else {
                throw CohereBenchmarkError.invalidClip(clip.name)
            }
        }

        let loadStart = clock()
        let (decoder, actualThreads) = try load(requestedBackend.preferMetal, Int32(requestedThreads))
        let loadEnd = clock()
        guard actualThreads >= 1 else { throw CohereBenchmarkError.invalidThreadCount(actualThreads) }
        guard loadEnd >= loadStart else { throw CohereBenchmarkError.nonPositiveDuration("model load") }
        let loadMs = Double(loadEnd - loadStart) / 1_000_000.0

        let actualBackend = decoder.selectedBackend.lowercased()
        // The native library identifies a specific Metal device, e.g. MTL0.
        // Keep that name in the report. Only a CPU fallback can be allowed explicitly.
        let backendMatched = actualBackend == requestedBackend.rawValue ||
            (requestedBackend == .metal && actualBackend.wholeMatch(of: /mtl[0-9]+/) != nil)
        let allowedFallback = !requireRequestedBackend && requestedBackend == .metal && actualBackend == "cpu"
        guard backendMatched || allowedFallback else {
            throw CohereBenchmarkError.unexpectedBackend(requested: requestedBackend, actual: actualBackend)
        }

        var clipResults: [CohereBenchmarkClipResult] = []
        clipResults.reserveCapacity(clips.count)

        for clip in clips {
            var reference: CohereRecognizedWords?
            for _ in 0..<warmupPasses {
                let output = try decoder.decode(clip.samples, language: nil)
                guard !output.partial else { throw CohereBenchmarkError.partialOutput(clip: clip.name) }
                guard !output.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw CohereBenchmarkError.emptyTranscript(clip: clip.name)
                }
                guard !output.words.isEmpty else {
                    throw CohereBenchmarkError.emptyWords(clip: clip.name)
                }
                _ = try CohereWords.decodedWords(output)
                if let expected = reference {
                    guard output == expected else {
                        throw CohereBenchmarkError.unstableOutput(clip: clip.name, pass: 0)
                    }
                } else {
                    reference = output
                }
            }
            guard let expected = reference else {
                throw CohereBenchmarkError.emptyTranscript(clip: clip.name)
            }
            let digest = try outputDigest(expected)

            var passDurationsMs: [Double] = []
            passDurationsMs.reserveCapacity(measuredPasses)
            for pass in 1...measuredPasses {
                let start = clock()
                let output = try decoder.decode(clip.samples, language: nil)
                let end = clock()
                guard end > start else {
                    throw CohereBenchmarkError.nonPositiveDuration(clip.name)
                }
                guard output == expected else {
                    throw CohereBenchmarkError.unstableOutput(clip: clip.name, pass: pass)
                }
                passDurationsMs.append(Double(end &- start) / 1_000_000.0)
            }

            let medianMs = try median(passDurationsMs)
            clipResults.append(CohereBenchmarkClipResult(
                name: clip.name,
                sampleRateHz: clip.sampleRateHz,
                sampleCount: clip.samples.count,
                audioDurationMs: clip.audioDurationMs,
                warmupPasses: warmupPasses,
                measuredPasses: measuredPasses,
                passDurationsMs: passDurationsMs,
                medianMs: medianMs,
                wordCount: expected.words.count,
                outputSha256: digest,
                partial: expected.partial,
                stableAcrossPasses: true
            ))
        }

        let totalAudioDurationMs = clipResults.reduce(0.0) { $0 + $1.audioDurationMs }
        let sumClipMedianMs = clipResults.reduce(0.0) { $0 + $1.medianMs }
        let throughputX = try throughput(totalAudioDurationMs: totalAudioDurationMs, sumClipMedianMs: sumClipMedianMs)

        return CohereBenchmarkBackendResult(
            requestedBackend: requestedBackend,
            actualBackend: actualBackend,
            backendMatchedRequest: backendMatched,
            requestedThreads: requestedThreads,
            actualThreads: actualThreads,
            loadMs: loadMs,
            clips: clipResults,
            totalAudioDurationMs: totalAudioDurationMs,
            sumClipMedianMs: sumClipMedianMs,
            throughputX: throughputX
        )
    }

    public static func encodeReport(_ report: CohereBenchmarkReport) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(report)
    }
}
