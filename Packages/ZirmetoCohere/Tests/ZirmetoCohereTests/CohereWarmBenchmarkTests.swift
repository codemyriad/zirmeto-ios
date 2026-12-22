import Foundation
import Testing
@testable import ZirmetoCohere
import ZirmetoEngine
import ZirmetoNotebook

@Suite struct CohereWarmBenchmarkTests {
    private final class FakeDecoder: CohereDecoding {
        let selectedBackend: String
        private let handler: (_ callIndex: Int, _ sampleCount: Int, _ language: String?) throws -> CohereRecognizedWords
        private var calls = 0

        init(selectedBackend: String,
             handler: @escaping (_ callIndex: Int, _ sampleCount: Int, _ language: String?) throws -> CohereRecognizedWords) {
            self.selectedBackend = selectedBackend
            self.handler = handler
        }

        func decode(_ samples: [Float], language: String?) throws -> CohereRecognizedWords {
            calls += 1
            return try handler(calls, samples.count, language)
        }
    }

    private final class StepClock {
        private var timestamps: [UInt64]
        private var index = 0

        init(milliseconds: [Double]) {
            self.timestamps = milliseconds.map { UInt64(($0 * 1_000_000.0).rounded()) }
        }

        func now() -> UInt64 {
            defer { index += 1 }
            return timestamps[index]
        }
    }

    private static func sampleClips() -> [CohereBenchmarkClipInput] {
        // 10.56 s (168,960 samples) + 11.00 s (176,000 samples) = 21,560 ms total at 16 kHz.
        [
            CohereBenchmarkClipInput(name: "fleurs-en.wav", sampleRateHz: 16_000, samples: Array(repeating: 0.1, count: 168_960)),
            CohereBenchmarkClipInput(name: "jfk.wav", sampleRateHz: 16_000, samples: Array(repeating: 0.2, count: 176_000)),
        ]
    }

    private static func sampleOutput(for sampleCount: Int) -> CohereRecognizedWords {
        if sampleCount == 168_960 {
            return CohereRecognizedWords(
                text: "SECRET_FLEURS_TRANSCRIPT_DO_NOT_LOG",
                words: [
                    CohereRawWord(text: "SECRET_FLEURS", startMs: 100, endMs: 500),
                    CohereRawWord(text: "TRANSCRIPT", startMs: 520, endMs: 900),
                ]
            )
        }
        return CohereRecognizedWords(
            text: "SECRET_JFK_TRANSCRIPT_DO_NOT_LOG",
            words: [
                CohereRawWord(text: "SECRET_JFK", startMs: 0, endMs: 400),
                CohereRawWord(text: "SPEECH", startMs: 420, endMs: 850),
                CohereRawWord(text: "TOKEN", startMs: 900, endMs: 1_200),
            ]
        )
    }

    private static func sampleManifest(metal: Bool = true) -> CohereRuntimeManifest {
        CohereRuntimeManifest(
            engine: "transcribe.cpp",
            engineVersion: "0.6.0",
            engineRevision: "fcdf11ce393741db1bf7a84c9d3b6d74c6684866",
            patches: [
                CohereBenchmarkPatch(name: "transcribe-auto-cjk.patch", sha256: "aaaa"),
                CohereBenchmarkPatch(name: "transcribe-metal.patch", sha256: "bbbb"),
            ],
            target: metal ? "ios-arm64" : "ios-sim-arm64",
            minimumOS: "18.0",
            metal: metal
        )
    }

    @Test func medianComputesOddAndEvenCounts() throws {
        #expect(try CohereWarmBenchmark.median([300.0, 100.0, 200.0]) == 200.0)
        #expect(try CohereWarmBenchmark.median([40.0, 10.0, 30.0, 20.0]) == 25.0)
        #expect(throws: CohereBenchmarkError.emptyValues) {
            _ = try CohereWarmBenchmark.median([])
        }
    }

    @Test func throughputDividesTotalAudioBySumOfClipMedians() throws {
        // Matches 21,560 ms / (251.917 + 242.601) ms = 43.59800856...x (43.60x)
        let value = try CohereWarmBenchmark.throughput(
            totalAudioDurationMs: 21_560.0,
            sumClipMedianMs: 251.917 + 242.601
        )
        #expect(abs(value - (21_560.0 / 494.518)) < 1e-12)
        #expect(String(format: "%.2f", value) == "43.60")
        #expect(throws: CohereBenchmarkError.nonPositiveMedianSum) {
            _ = try CohereWarmBenchmark.throughput(totalAudioDurationMs: 21_560.0, sumClipMedianMs: 0.0)
        }
    }

    @Test func runSeparatesLoadFromWarmDecodeExcludesWarmupAndOmitsTranscripts() throws {
        // Clock pairs:
        // load: 100 -> 245 (145 ms)
        // clip 1 (warmup is not timed): pass1 1000->1260 (260), pass2 2000->2240 (240), pass3 3000->3250 (250) -> median 250
        // clip 2 (warmup is not timed): pass1 4000->4210 (210), pass2 5000->5190 (190), pass3 6000->6200 (200) -> median 200
        let clock = StepClock(milliseconds: [
            100, 245,
            1000, 1260, 2000, 2240, 3000, 3250,
            4000, 4210, 5000, 5190, 6000, 6200,
        ])
        var seenLanguages: [String?] = []
        var seenPreferMetal: Bool?
        var seenThreads: Int32?

        let result = try CohereWarmBenchmark.run(
            requestedBackend: .metal,
            requestedThreads: 4,
            warmupPasses: 1,
            measuredPasses: 3,
            clips: Self.sampleClips(),
            load: { preferMetal, threads in
                seenPreferMetal = preferMetal
                seenThreads = threads
                let decoder = FakeDecoder(selectedBackend: "Metal") { _, count, language in
                    seenLanguages.append(language)
                    return Self.sampleOutput(for: count)
                }
                return (decoder, Int(threads))
            },
            clock: { clock.now() }
        )

        #expect(seenPreferMetal == true)
        #expect(seenThreads == 4)
        // 2 clips * (1 warmup + 3 measured) = 8 auto-language calls (nil)
        #expect(seenLanguages.count == 8)
        #expect(seenLanguages.allSatisfy { $0 == nil })

        #expect(result.requestedBackend == .metal)
        #expect(result.actualBackend == "metal")
        #expect(result.backendMatchedRequest == true)
        #expect(result.requestedThreads == 4)
        #expect(result.actualThreads == 4)
        #expect(result.loadMs == 145.0)
        #expect(result.clips.count == 2)

        #expect(result.clips[0].name == "fleurs-en.wav")
        #expect(result.clips[0].audioDurationMs == 10_560.0)
        #expect(result.clips[0].passDurationsMs == [260.0, 240.0, 250.0])
        #expect(result.clips[0].medianMs == 250.0)
        #expect(result.clips[0].wordCount == 2)
        #expect(result.clips[0].stableAcrossPasses == true)

        #expect(result.clips[1].name == "jfk.wav")
        #expect(result.clips[1].audioDurationMs == 11_000.0)
        #expect(result.clips[1].passDurationsMs == [210.0, 190.0, 200.0])
        #expect(result.clips[1].medianMs == 200.0)
        #expect(result.clips[1].wordCount == 3)
        #expect(result.clips[1].stableAcrossPasses == true)

        #expect(result.totalAudioDurationMs == 21_560.0)
        #expect(result.sumClipMedianMs == 450.0)
        #expect(abs(result.throughputX - (21_560.0 / 450.0)) < 1e-9)

        let report = CohereBenchmarkReport(
            hardware: CohereBenchmarkHardware(
                environmentKind: .physicalDevice,
                deviceModel: "iPhone17,1",
                osName: "iOS",
                osVersion: "18.6",
                processorCount: 6,
                physicalMemoryBytes: 8 << 30
            ),
            runtime: CohereBenchmarkRuntimeInfo(manifest: Self.sampleManifest(metal: true)),
            runs: [result]
        )
        let data = try CohereWarmBenchmark.encodeReport(report)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(!json.contains("SECRET_FLEURS"))
        #expect(!json.contains("SECRET_JFK"))
        #expect(!json.contains("SPEECH"))
        #expect(json.contains("\"label\" : \"ios-physical-device\""))
        #expect(json.contains("\"isSimulatorSmoke\" : false"))

        let decoded = try JSONDecoder().decode(CohereBenchmarkReport.self, from: data)
        #expect(decoded == report)
    }

    @Test func simulatorSmokeReportIsLabeledDistinctly() throws {
        let hardware = CohereBenchmarkHardware(
            environmentKind: .simulatorSmoke,
            deviceModel: "iPhone17,1",
            osName: "iOS Simulator",
            osVersion: "27.0",
            processorCount: 8,
            physicalMemoryBytes: 16 << 30
        )
        let report = CohereBenchmarkReport(
            hardware: hardware,
            runtime: CohereBenchmarkRuntimeInfo(manifest: Self.sampleManifest(metal: false)),
            runs: []
        )
        #expect(report.isSimulatorSmoke == true)
        #expect(report.label == "ios-simulator-smoke-not-device-measurement")
        #expect(report.hardware.environmentKind == .simulatorSmoke)
    }

    @Test func runRejectsUnstableTextOrWordTimestampsAcrossPasses() {
        let clip = [CohereBenchmarkClipInput(name: "fleurs-en.wav", sampleRateHz: 16_000, samples: [0.1, 0.2])]
        let stable = CohereRecognizedWords(
            text: "hello world",
            words: [
                CohereRawWord(text: "hello", startMs: 100, endMs: 300),
                CohereRawWord(text: "world", startMs: 320, endMs: 600),
            ]
        )
        let driftedTimestamp = CohereRecognizedWords(
            text: "hello world",
            words: [
                CohereRawWord(text: "hello", startMs: 100, endMs: 300),
                CohereRawWord(text: "world", startMs: 330, endMs: 600),
            ]
        )

        let clock = StepClock(milliseconds: [0, 10, 100, 110, 200, 210, 300, 310])
        #expect(throws: CohereBenchmarkError.unstableOutput(clip: "fleurs-en.wav", pass: 2)) {
            _ = try CohereWarmBenchmark.run(
                requestedBackend: .cpu,
                clips: clip,
                load: { _, threads in
                    // Call 1 = warmup, Call 2 = pass 1, Call 3 = pass 2 (drifts)
                    let decoder = FakeDecoder(selectedBackend: "cpu") { call, _, _ in
                        call == 3 ? driftedTimestamp : stable
                    }
                    return (decoder, Int(threads))
                },
                clock: { clock.now() }
            )
        }
    }

    @Test func runEnforcesActualBackendVerification() throws {
        let clip = [CohereBenchmarkClipInput(name: "jfk.wav", sampleRateHz: 16_000, samples: [0.1, 0.2])]
        let output = CohereRecognizedWords(text: "ok", words: [CohereRawWord(text: "ok", startMs: 0, endMs: 100)])

        let gpuClock = StepClock(milliseconds: [0, 10, 100, 120, 200, 220, 300, 320])
        let device = try CohereWarmBenchmark.run(
            requestedBackend: .metal,
            clips: clip,
            load: { _, threads in
                (FakeDecoder(selectedBackend: "MTL0") { _, _, _ in output }, Int(threads))
            },
            clock: { gpuClock.now() }
        )
        #expect(device.backendMatchedRequest)
        #expect(device.actualBackend == "mtl0")

        let unknownClock = StepClock(milliseconds: [0, 10])
        #expect(throws: CohereBenchmarkError.unexpectedBackend(requested: .metal, actual: "mtl0-unknown")) {
            _ = try CohereWarmBenchmark.run(
                requestedBackend: .metal,
                requireRequestedBackend: false,
                clips: clip,
                load: { _, threads in
                    (FakeDecoder(selectedBackend: "mtl0-unknown") { _, _, _ in output }, Int(threads))
                },
                clock: { unknownClock.now() }
            )
        }

        // Forced CPU never tolerates a non-CPU backend even when requireRequestedBackend is false.
        let cpuClock = StepClock(milliseconds: [0, 10])
        #expect(throws: CohereBenchmarkError.unexpectedBackend(requested: .cpu, actual: "metal")) {
            _ = try CohereWarmBenchmark.run(
                requestedBackend: .cpu,
                requireRequestedBackend: false,
                clips: clip,
                load: { _, threads in
                    (FakeDecoder(selectedBackend: "metal") { _, _, _ in output }, Int(threads))
                },
                clock: { cpuClock.now() }
            )
        }

        // Metal with requireRequestedBackend == true rejects silent fallback to CPU.
        let metalStrictClock = StepClock(milliseconds: [0, 10])
        #expect(throws: CohereBenchmarkError.unexpectedBackend(requested: .metal, actual: "cpu")) {
            _ = try CohereWarmBenchmark.run(
                requestedBackend: .metal,
                requireRequestedBackend: true,
                clips: clip,
                load: { _, threads in
                    (FakeDecoder(selectedBackend: "cpu") { _, _, _ in output }, Int(threads))
                },
                clock: { metalStrictClock.now() }
            )
        }

        // Metal with requireRequestedBackend == false records the fallback explicitly.
        let metalFallbackClock = StepClock(milliseconds: [0, 10, 100, 120, 200, 220, 300, 320])
        let fallback = try CohereWarmBenchmark.run(
            requestedBackend: .metal,
            requireRequestedBackend: false,
            clips: clip,
            load: { _, threads in
                (FakeDecoder(selectedBackend: "cpu") { _, _, _ in output }, Int(threads))
            },
            clock: { metalFallbackClock.now() }
        )
        #expect(fallback.requestedBackend == .metal)
        #expect(fallback.actualBackend == "cpu")
        #expect(fallback.backendMatchedRequest == false)
    }

    @Test func rejectsTruncatedOutputAndOutOfRangeThreadRequests() {
        let clip = CohereBenchmarkClipInput(name: "short", sampleRateHz: 16_000, samples: [0.1])
        let truncated = CohereRecognizedWords(text: "ok", words: [
            CohereRawWord(text: "ok", startMs: 0, endMs: 100)
        ], partial: true)
        for threads in [Int.max, 5, 0] {
            #expect(throws: CohereBenchmarkError.invalidThreadCount(threads)) {
                _ = try CohereWarmBenchmark.run(
                    requestedBackend: .cpu, requestedThreads: threads, clips: [clip],
                    load: { _, _ in (FakeDecoder(selectedBackend: "cpu") { _, _, _ in truncated }, 4) }
                )
            }
        }
        let clock = StepClock(milliseconds: [0, 1])
        #expect(throws: CohereBenchmarkError.partialOutput(clip: "short")) {
            _ = try CohereWarmBenchmark.run(
                requestedBackend: .cpu, clips: [clip],
                load: { _, _ in (FakeDecoder(selectedBackend: "cpu") { _, _, _ in truncated }, 4) },
                clock: { clock.now() }
            )
        }
    }

    @Test func runRejectsFewerThanThreeMeasuredPassesAndEmptyInputs() {
        let clip = [CohereBenchmarkClipInput(name: "jfk.wav", sampleRateHz: 16_000, samples: [0.1])]
        let output = CohereRecognizedWords(text: "ok", words: [CohereRawWord(text: "ok", startMs: 0, endMs: 100)])

        #expect(throws: CohereBenchmarkError.invalidMeasuredPasses(2)) {
            _ = try CohereWarmBenchmark.run(
                requestedBackend: .cpu,
                measuredPasses: 2,
                clips: clip,
                load: { _, threads in (FakeDecoder(selectedBackend: "cpu") { _, _, _ in output }, Int(threads)) }
            )
        }
        #expect(throws: CohereBenchmarkError.emptyClips) {
            _ = try CohereWarmBenchmark.run(
                requestedBackend: .cpu,
                clips: [],
                load: { _, threads in (FakeDecoder(selectedBackend: "cpu") { _, _, _ in output }, Int(threads)) }
            )
        }
    }

    @Test func parseBackendsSelectsEnvironmentDefaultsAndExplicitLists() throws {
        #expect(try CohereWarmBenchmark.parseBackends(nil, environmentKind: .physicalDevice) == [.metal, .cpu])
        #expect(try CohereWarmBenchmark.parseBackends(nil, environmentKind: .simulatorSmoke) == [.cpu])
        #expect(try CohereWarmBenchmark.parseBackends("both", environmentKind: .physicalDevice) == [.metal, .cpu])
        #expect(try CohereWarmBenchmark.parseBackends("cpu,metal,cpu", environmentKind: .physicalDevice) == [.cpu, .metal])
        #expect(try CohereWarmBenchmark.parseBackends("cpu", environmentKind: .simulatorSmoke) == [.cpu])
    }
}
