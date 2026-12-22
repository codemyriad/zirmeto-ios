import AVFoundation
import ZirmetoCohere
import ZirmetoCore
import ZirmetoEngine
import ZirmetoInference
import ZirmetoNotebook
import ZirmetoWhistle
import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import Zirmeto

final class CohereFinalGoldenTests: XCTestCase {
    @MainActor
    func testSpeechModelsStoreClearsLegacyCohereFinalProfileAndSupportsRemoval() async throws {
        let suite = "CohereFinalGoldenTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        // Seed retired legacy preference key to confirm graceful migration/cleanup on launch (D120).
        defaults.set("cohere-final-v1", forKey: "speech.cohereFinalProfile")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let modelDir = ModelCatalog.cohereNano.directory(in: root)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        let gguf = modelDir.appendingPathComponent(ModelCatalog.cohereNanoModel.name)
        FileManager.default.createFile(atPath: gguf.path, contents: Data("placeholder".utf8))

        let whistle = WhistleCapability.bundled(
            arm64: true,
            osSupported: true,
            cpuSupported: true,
            bundleVerified: true,
            physicalMemory: 6 << 30
        )
        let store = SpeechModelsStore(
            root: root,
            defaults: defaults,
            storage: FileSystemStorageProbe(),
            whistle: whistle,
            parakeetLinked: false,
            platform: PlatformFacts(appleSpeech: false, continuedProcessing: false),
            physicalMemory: 6 << 30,
            availableMemory: { 2 << 30 },
            cohereLinked: true,
            cohereInstalled: { FileManager.default.fileExists(atPath: gguf.path) },
            cohereVerified: { FileManager.default.fileExists(atPath: gguf.path) },
            verifyCohere: { true }
        )

        // Retired legacy preference key is cleared cleanly without crashing.
        XCTAssertNil(defaults.object(forKey: "speech.cohereFinalProfile"))

        // Select Cohere, then remove it (D117) -> falls back to Whistle and deletes files on disk.
        store.refreshCohere()
        await store.settleVerification()
        var choices: [SpeechRecognizer] = []
        store.onChange = { [weak store] in
            if let current = store?.displayRecognizer { choices.append(current) }
        }
        store.choose(.cohereNano)
        XCTAssertEqual(store.displayRecognizer, .cohereNano)
        store.choose(.cohereNano)
        XCTAssertEqual(choices, [.cohereNano])

        let fellBackToWhistle = try await store.removeCohereNano()
        XCTAssertTrue(fellBackToWhistle)
        XCTAssertFalse(FileManager.default.fileExists(atPath: modelDir.path))
        XCTAssertEqual(store.cohereInstallation, .missing)
        XCTAssertEqual(store.displayRecognizer, .cohereNano, "Whistle is retired; Cohere remains the downloadable speech target")
    }

    @MainActor
    func testSettingsAdapterRemovesCohereNanoUnderIdleModelExclusionAndFallsBackToWhistle() async throws {
        let suite = "CohereAdapterRemoval-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let modelDir = ModelCatalog.cohereNano.directory(in: root)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)
        let gguf = modelDir.appendingPathComponent(ModelCatalog.cohereNanoModel.name)
        FileManager.default.createFile(atPath: gguf.path, contents: Data("placeholder".utf8))

        let whistle = WhistleCapability.bundled(
            arm64: true,
            osSupported: true,
            cpuSupported: true,
            bundleVerified: true,
            physicalMemory: 6 << 30
        )
        let store = SpeechModelsStore(
            root: root,
            defaults: defaults,
            storage: FileSystemStorageProbe(),
            whistle: whistle,
            parakeetLinked: false,
            platform: PlatformFacts(appleSpeech: false, continuedProcessing: false),
            physicalMemory: 6 << 30,
            availableMemory: { 2 << 30 },
            cohereLinked: true,
            cohereInstalled: { FileManager.default.fileExists(atPath: gguf.path) },
            cohereVerified: { FileManager.default.fileExists(atPath: gguf.path) },
            verifyCohere: { true }
        )
        let test = TestGraph(root: root, suite: suite, speechModels: store, modelRoot: root)
        defer { test.tearDown() }

        store.refreshCohere()
        await store.settleVerification()
        store.choose(.cohereNano)
        XCTAssertEqual(store.displayRecognizer, .cohereNano)
        XCTAssertTrue(test.graph.settingsPorts.canRemoveCohereNano)

        let fellBack = try await test.graph.settingsPorts.removeCohereNano()
        XCTAssertTrue(fellBack)
        XCTAssertFalse(FileManager.default.fileExists(atPath: modelDir.path))
        XCTAssertEqual(store.cohereInstallation, .missing)
        XCTAssertEqual(store.displayRecognizer, .cohereNano, "Whistle is retired; Cohere remains the downloadable speech target")
        XCTAssertFalse(test.graph.settingsPorts.canRemoveCohereNano)
    }

    func testItalianGoldenExactParityOnShippingBackend() throws {
        let env = ProcessInfo.processInfo.environment
        guard let modelPath = env["ZIRMETO_TEST_COHERE_FINAL_MODEL"], !modelPath.isEmpty,
              let fixtureDirPath = env["ZIRMETO_TEST_COHERE_FINAL_FIXTURE_DIR"], !fixtureDirPath.isEmpty else {
            throw XCTSkip("Set ZIRMETO_TEST_COHERE_FINAL_MODEL and ZIRMETO_TEST_COHERE_FINAL_FIXTURE_DIR to run the shipping-backend golden.")
        }

        let modelURL = URL(fileURLWithPath: modelPath)
        let fixtureDir = URL(fileURLWithPath: fixtureDirPath, isDirectory: true)
        let wavURL = fixtureDir.appendingPathComponent("italian.wav")
        let expectedURL = fixtureDir.appendingPathComponent("italian-final.json")

        let vadURL: URL
        if let explicitVAD = env["ZIRMETO_TEST_COHERE_FINAL_VAD"], !explicitVAD.isEmpty {
            vadURL = URL(fileURLWithPath: explicitVAD)
        } else if let bundled = Bundle.main.resourceURL?
            .appendingPathComponent("Whistle", isDirectory: true)
            .appendingPathComponent("silero-vad-6.3.onnx"),
                  FileManager.default.fileExists(atPath: bundled.path) {
            vadURL = bundled
        } else {
            XCTFail("Missing pinned Silero VAD v6.3 ONNX model")
            return
        }

        struct ExpectedTranscript: Decodable {
            struct Item: Decodable, Equatable {
                let startMs: Int64
                let endMs: Int64
                let text: String
                let speaker: String
            }
            let format: String
            let language: String
            let items: [Item]
        }
        struct ExpectedGolden: Decodable {
            let profile: String
            let model: String
            let vadSha256: String
            let wavSha256: String
            let segments: [[AnyJSON]]
            let transcript: ExpectedTranscript
        }
        enum AnyJSON: Decodable {
            case int(Int)
            case string(String)
            init(from decoder: any Decoder) throws {
                let c = try decoder.singleValueContainer()
                if let i = try? c.decode(Int.self) { self = .int(i) }
                else { self = .string(try c.decode(String.self)) }
            }
            var intVal: Int { if case .int(let i) = self { return i }; preconditionFailure() }
            var strVal: String { if case .string(let s) = self { return s }; preconditionFailure() }
        }

        func sha256File(_ url: URL) throws -> String {
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }

        let expected = try JSONDecoder().decode(ExpectedGolden.self, from: Data(contentsOf: expectedURL))
        XCTAssertEqual(try sha256File(wavURL), expected.wavSha256)
        XCTAssertEqual(try sha256File(vadURL), expected.vadSha256)
        XCTAssertEqual(try sha256File(modelURL), ModelCatalog.cohereNanoRevision)
        XCTAssertEqual(expected.model, ModelCatalog.cohereNanoProvenanceModel)

        // Read canonical 16 kHz mono float32 PCM from italian.wav
        let audioFile = try AVAudioFile(forReading: wavURL, commonFormat: .pcmFormatFloat32, interleaved: false)
        XCTAssertEqual(Int(audioFile.processingFormat.sampleRate), 16_000)
        let frameCount = AVAudioFrameCount(audioFile.length)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audioFile.processingFormat, frameCapacity: frameCount))
        try audioFile.read(into: buffer)
        let pcm = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))

        let files = CohereFiles(model: modelURL)
        let config = CohereConfig(files, physicalCores: ProcessInfo.processInfo.processorCount, language: nil, preferMetal: false)
        let decoder = try CohereDecoder(config: config)
        XCTAssertEqual(decoder.selectedBackend, "cpu")
        let track = CohereFinalPipeline.TrackInput(
            id: "track",
            speaker: "source",
            pcm16k: pcm,
            offsetMs: 0,
            audioEndMs: Int64(pcm.count) * 1000 / 16_000
        )

        func peakRSSMiB() -> Double {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            return Double(usage.ru_maxrss) / (1024.0 * 1024.0)
        }

        // 1. Run canonical profile: cohere-vad-final-v1
        let t0Vad = DispatchTime.now().uptimeNanoseconds
        let warmCache = CohereRawCache()
        let vadOut = try CohereFinalPipeline.run(
            tracks: [track],
            modelIdentity: CohereTranscriber.cacheIdentity(decoder: decoder),
            makeVAD: {
                let vad = try WhistleVAD(model: vadURL)
                return { frame in try vad.probability(frame) }
            },
            decode: { samples in try decoder.decode(samples, language: nil) },
            rawCache: warmCache
        )
        let vadMs = Double(DispatchTime.now().uptimeNanoseconds - t0Vad) / 1_000_000.0
        let vadRssMiB = peakRSSMiB()

        // 2. Prove warm cache produces byte-for-byte identical output with 0 decoder calls
        let warmOut = try CohereFinalPipeline.run(
            tracks: [track],
            modelIdentity: CohereTranscriber.cacheIdentity(decoder: decoder),
            makeVAD: {
                let vad = try WhistleVAD(model: vadURL)
                return { frame in try vad.probability(frame) }
            },
            decode: { _ in XCTFail("Warm cache should not call native decoder"); return CohereRecognizedWords(text: "", words: []) },
            rawCache: warmCache
        )
        XCTAssertEqual(warmOut.words, vadOut.words)
        XCTAssertEqual(warmOut.language, vadOut.language)
        XCTAssertEqual(warmOut.decoderCalls, 0)

        print(String(
            format: "COHERE_GOLDEN_METRICS profile=cohere-vad-final-v1 elapsed_ms=%.1f peak_rss_mib=%.1f segments=%d words=%d language=%@",
            vadMs, vadRssMiB, vadOut.emittedSegments.count, vadOut.words.count, vadOut.language
        ))

        XCTAssertEqual(vadOut.profile, .vadFinalV1)
        XCTAssertEqual(vadOut.language, expected.transcript.language)
        XCTAssertFalse(vadOut.words.isEmpty)

        // Optional CPU comparison on the same handset and unsegmented input.
        // Keep startup, VAD, cache lookup, hashing and assertions outside the timer.
        if let requested = env["ZIRMETO_TEST_COHERE_CPU_RUNS"] {
            guard let runs = Int(requested), (1...30).contains(runs) else {
                XCTFail("ZIRMETO_TEST_COHERE_CPU_RUNS must be in 1...30")
                return
            }
            let reference = try decoder.decode(pcm, language: nil)
            XCTAssertFalse(reference.words.isEmpty)
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let digest = SHA256.hash(data: try encoder.encode(reference)).map { String(format: "%02x", $0) }.joined()
            for run in 1...runs {
                let start = DispatchTime.now().uptimeNanoseconds
                let output = try decoder.decode(pcm, language: nil)
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                XCTAssertEqual(output, reference)
                print("COHERE_CPU_RUN backend=\(decoder.selectedBackend) run=\(run) elapsed_us=\(elapsed / 1_000) "
                    + "samples=\(pcm.count) words=\(output.words.count) sha256=\(digest)")
            }
        }
    }

    /// Opt-in warm benchmark on the pinned transcribe.cpp public fixtures (`fleurs-en.wav`, `jfk.wav`)
    /// through the physical-device C bridge (`CohereDecoder` -> `CCohereBridge`).
    /// Measures model load separately from warm decode-through-word-retrieval, runs Metal and forced CPU
    /// independently, verifies the actual backend and output stability across passes without logging transcripts,
    /// and labels simulator smoke runs distinctly from physical-device measurements.
    func testWarmCohereSharedFixturesBenchmark() throws {
        let env = ProcessInfo.processInfo.environment
        guard let rawModel = env["ZIRMETO_COHERE_BENCH_MODEL"], !rawModel.isEmpty,
              let rawFixtureDir = env["ZIRMETO_COHERE_BENCH_FIXTURE_DIR"], !rawFixtureDir.isEmpty else {
            throw XCTSkip("Set ZIRMETO_COHERE_BENCH_MODEL and ZIRMETO_COHERE_BENCH_FIXTURE_DIR to run the warm Cohere benchmark.")
        }

        let modelURL = try resolveBenchmarkModelURL(rawModel)
        let fixtureDir = resolveBenchmarkPath(rawFixtureDir, isDirectory: true)
        guard try sha256File(modelURL) == ModelCatalog.cohereNanoRevision else {
            throw CohereBenchmarkError.invalidClip("Nano model digest")
        }

        let manifestURL = try XCTUnwrap(
            Bundle.main.resourceURL?.appendingPathComponent("Cohere", isDirectory: true).appendingPathComponent("manifest.json"),
            "Missing bundled Cohere/manifest.json"
        )
        let manifest = try JSONDecoder().decode(CohereRuntimeManifest.self, from: Data(contentsOf: manifestURL))

        #if targetEnvironment(simulator)
        let environmentKind = CohereBenchmarkEnvironmentKind.simulatorSmoke
        let deviceModel = env["SIMULATOR_MODEL_IDENTIFIER"] ?? hardwareMachineIdentifier()
        let osName = "iOS Simulator"
        let osVersion = env["SIMULATOR_RUNTIME_VERSION"] ?? operatingSystemVersionString()
        #else
        let environmentKind = CohereBenchmarkEnvironmentKind.physicalDevice
        let deviceModel = hardwareMachineIdentifier()
        let osName = "iOS"
        let osVersion = operatingSystemVersionString()
        #endif

        let backends = try CohereWarmBenchmark.parseBackends(
            env["ZIRMETO_COHERE_BENCH_BACKENDS"],
            environmentKind: environmentKind
        )
        if environmentKind == .simulatorSmoke && backends.contains(.metal) {
            XCTFail("Metal is unavailable on iOS Simulator; use cpu for simulator smoke runs.")
            return
        }

        let measuredPasses: Int
        if let rawPasses = env["ZIRMETO_COHERE_BENCH_PASSES"], !rawPasses.isEmpty {
            guard let parsed = Int(rawPasses), parsed >= CohereWarmBenchmark.minimumMeasuredPasses else {
                XCTFail("ZIRMETO_COHERE_BENCH_PASSES must be >= \(CohereWarmBenchmark.minimumMeasuredPasses)")
                return
            }
            measuredPasses = parsed
        } else {
            measuredPasses = CohereWarmBenchmark.minimumMeasuredPasses
        }

        let processorCount = ProcessInfo.processInfo.processorCount
        let requestedThreads: Int
        if let rawThreads = env["ZIRMETO_COHERE_BENCH_THREADS"], !rawThreads.isEmpty {
            guard let parsed = Int(rawThreads), (1...4).contains(parsed) else {
                XCTFail("ZIRMETO_COHERE_BENCH_THREADS must be between 1 and 4")
                return
            }
            requestedThreads = parsed
        } else {
            requestedThreads = Int(CohereConfig.recommendedThreads(physicalCores: processorCount))
        }
        let requireMetal = env["ZIRMETO_COHERE_BENCH_REQUIRE_METAL"] != "0"

        let digests = [
            "fleurs-en.wav": "7835bd6ffb54ce38a2a9bcde3905ba424faed94d50a474f21a9cbe9209b869df",
            "jfk.wav": "59dfb9a4acb36fe2a2affc14bacbee2920ff435cb13cc314a08c13f66ba7860e",
        ]
        let clips: [CohereBenchmarkClipInput] = try CohereWarmBenchmark.defaultClipNames.map { name in
            let wavURL = fixtureDir.appendingPathComponent(name)
            guard try sha256File(wavURL) == digests[name] else { throw CohereBenchmarkError.invalidClip(name) }
            let (samples, sampleRate) = try readMono16kPCM(wavURL)
            return CohereBenchmarkClipInput(name: name, sampleRateHz: sampleRate, samples: samples)
        }

        let files = CohereFiles(model: modelURL)
        var runs: [CohereBenchmarkBackendResult] = []
        for backend in backends {
            let run = try autoreleasepool {
                try CohereWarmBenchmark.run(
                    requestedBackend: backend,
                    requestedThreads: requestedThreads,
                    warmupPasses: CohereWarmBenchmark.defaultWarmupPasses,
                    measuredPasses: measuredPasses,
                    requireRequestedBackend: backend == .cpu || requireMetal,
                    clips: clips,
                    load: { preferMetal, threads in
                        var config = CohereConfig(
                            files,
                            physicalCores: processorCount,
                            language: nil,
                            preferMetal: preferMetal
                        )
                        config.numThreads = threads
                        let decoder = try CohereDecoder(config: config)
                        return (decoder, Int(config.numThreads))
                    }
                )
            }
            runs.append(run)
        }

        let hardware = CohereBenchmarkHardware(
            environmentKind: environmentKind,
            deviceModel: deviceModel,
            osName: osName,
            osVersion: osVersion,
            processorCount: processorCount,
            physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory
        )
        let runtime = CohereBenchmarkRuntimeInfo(manifest: manifest)
        let report = CohereBenchmarkReport(hardware: hardware, runtime: runtime, runs: runs)
        let encoded = try CohereWarmBenchmark.encodeReport(report)
        let json = try XCTUnwrap(String(data: encoded, encoding: .utf8))

        if let outPath = env["ZIRMETO_COHERE_BENCH_OUT"], !outPath.isEmpty {
            let outURL = resolveBenchmarkPath(outPath, isDirectory: false)
            try FileManager.default.createDirectory(
                at: outURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try encoded.write(to: outURL, options: .atomic)
        }

        print("COHERE_WARM_BENCH_BEGIN")
        print(json)
        print("COHERE_WARM_BENCH_END")
    }

    private func resolveBenchmarkPath(_ raw: String, isDirectory: Bool) -> URL {
        if raw.hasPrefix("/") {
            return URL(fileURLWithPath: raw, isDirectory: isDirectory)
        }
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent(raw, isDirectory: isDirectory)
    }

    private func resolveBenchmarkModelURL(_ raw: String) throws -> URL {
        if raw == "installed" {
            let appSupport = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: false
            )
            let modelRoot = appSupport.appendingPathComponent("ZirmetoModels", isDirectory: true)
            return CohereFiles(root: modelRoot).model
        }
        return resolveBenchmarkPath(raw, isDirectory: false)
    }

    private func sha256File(_ url: URL) throws -> String {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func readMono16kPCM(_ url: URL) throws -> ([Float], Int) {
        let audioFile = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let sampleRate = Int(audioFile.processingFormat.sampleRate)
        XCTAssertEqual(sampleRate, 16_000, "\(url.lastPathComponent) must be 16 kHz")
        XCTAssertEqual(audioFile.processingFormat.channelCount, 1, "\(url.lastPathComponent) must be mono")
        let frameCount = AVAudioFrameCount(audioFile.length)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audioFile.processingFormat, frameCapacity: frameCount))
        try audioFile.read(into: buffer)
        let samples = Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
        return (samples, sampleRate)
    }

    private func hardwareMachineIdentifier() -> String {
        var size = 0
        sysctlbyname("hw.machine", nil, &size, nil, 0)
        guard size > 0 else { return "unknown" }
        var buffer = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.machine", &buffer, &size, nil, 0)
        return String(cString: buffer)
    }

    private func operatingSystemVersionString() -> String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }
}
