import Foundation
import Testing
@testable import ZirmetoCohere
import ZirmetoEngine
import ZirmetoNotebook

@Suite struct CohereTests {
    @Test func cohereWordsPreserveTenMillisecondTimestampsAndPunctuation() throws {
        let raw = CohereRecognizedWords(
            text: "Hello, world! How are you?",
            words: [
                CohereRawWord(text: " Hello, ", startMs: 120, endMs: 410),
                CohereRawWord(text: "   ", startMs: 410, endMs: 420),
                CohereRawWord(text: "world!", startMs: 430, endMs: 790),
                CohereRawWord(text: "How", startMs: 850, endMs: 1020),
                CohereRawWord(text: "are", startMs: 1030, endMs: 1180),
                CohereRawWord(text: "you?", startMs: 1190, endMs: 1470),
            ]
        )
        let words = try CohereWords.decodedWords(raw)
        #expect(words.map(\.word.text) == ["Hello,", "world!", "How", "are", "you?"])
        #expect(words.map(\.word.startMs) == [120, 430, 850, 1030, 1190])
        #expect(words.map(\.word.endMs) == [410, 790, 1020, 1180, 1470])
        #expect(words.map(\.capMs) == [410, 790, 1020, 1180, 1470])
    }

    @Test func cohereWordsRejectInvalidTimestampsAndMissingTimings() {
        #expect(throws: JobFailure.timings) {
            try CohereWords.decodedWords(CohereRecognizedWords(text: "Untimed text", words: []))
        }
        #expect(throws: JobFailure.timings) {
            try CohereWords.decodedWords(CohereRecognizedWords(
                text: "Bad", words: [CohereRawWord(text: "Bad", startMs: -10, endMs: 100)]
            ))
        }
        #expect(throws: JobFailure.timings) {
            try CohereWords.decodedWords(CohereRecognizedWords(
                text: "Inverted", words: [CohereRawWord(text: "Inverted", startMs: 500, endMs: 400)]
            ))
        }
    }

    @Test func cohereWordsNormalizeSupportedFourteenLanguages() {
        let supported = ["ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh"]
        for code in supported {
            #expect(CohereWords.normalizedLanguage(code) == code)
        }
        #expect(CohereWords.normalizedLanguage("en-US") == "en")
        #expect(CohereWords.normalizedLanguage("pt_BR") == "pt")
        #expect(CohereWords.normalizedLanguage("zh-Hans") == "zh")
        #expect(CohereWords.normalizedLanguage("sv-SE") == nil)
        #expect(CohereWords.normalizedLanguage("") == nil)
        #expect(CohereWords.normalizedLanguage(nil) == nil)
    }

    @Test func cohereWordsHandleLargeTranscriptInput() throws {
        let count = 50_000
        let rawWords = (0..<count).map { i in
            CohereRawWord(text: i % 10 == 9 ? "word\(i)." : "word\(i)", startMs: Int64(i * 100), endMs: Int64(i * 100 + 80))
        }
        let decoded = try CohereWords.decodedWords(CohereRecognizedWords(text: "large", words: rawWords))
        #expect(decoded.count == count)
        #expect(decoded.first?.word.text == "word0")
        #expect(decoded.last?.word.text == "word49999.")
    }

    @Test func cohereConfigCapsThreadsToFourAndPhysicalCores() {
        #expect(CohereConfig.recommendedThreads(physicalCores: 0) == 1)
        #expect(CohereConfig.recommendedThreads(physicalCores: 1) == 1)
        #expect(CohereConfig.recommendedThreads(physicalCores: 2) == 2)
        #expect(CohereConfig.recommendedThreads(physicalCores: 4) == 4)
        #expect(CohereConfig.recommendedThreads(physicalCores: 6) == 4)
        #expect(CohereConfig.recommendedThreads(physicalCores: 12) == 4)
    }

    @Test func cohereCapabilityRespectsD75ThreeGigabyteFloor() {
        #expect(!SpeechCapability.cohereCapable(physicalMemory: (2 << 30) - 1))
        #expect(SpeechCapability.cohereCapable(physicalMemory: 2 << 30))
        #expect(SpeechCapability.cohereCapable(physicalMemory: 3 << 30))
        #expect(SpeechCapability.cohereCapable(physicalMemory: 4 << 30))
    }

    @Test func coherePolicyNeverAutoPromotesAndPreservesParakeetDefault() {
        let verifiedBoth = SpeechModelPolicy(
            whistleAvailable: true,
            parakeetLinked: true,
            physicalMemory: 4 << 30,
            availableMemory: 2 << 30,
            parakeetInstallation: .verified,
            availableDiskBytes: 2 << 30,
            downloadPlan: ModelPlan([]),
            cohereLinked: true,
            cohereInstallation: .verified
        )
        // Automatic prefers Cohere Transcribe 2 Nano; Whistle is retired; explicit Parakeet is preserved.
        #expect(verifiedBoth.selected(preference: .automatic) == .cohereNano)
        #expect(verifiedBoth.selected(preference: .whistle) == .cohereNano)
        #expect(verifiedBoth.selected(preference: .parakeet) == .parakeet)
        #expect(verifiedBoth.selected(preference: .cohereNano) == .cohereNano)

        // When only Cohere is verified (Parakeet missing), automatic uses Cohere.
        let onlyCohereVerified = SpeechModelPolicy(
            whistleAvailable: false,
            parakeetLinked: true,
            physicalMemory: 4 << 30,
            availableMemory: 2 << 30,
            parakeetInstallation: .missing,
            availableDiskBytes: 2 << 30,
            downloadPlan: ModelPlan([]),
            cohereLinked: true,
            cohereInstallation: .verified
        )
        #expect(onlyCohereVerified.selected(preference: .automatic) == .cohereNano)
        #expect(onlyCohereVerified.selected(preference: .cohereNano) == .cohereNano)

        // When Cohere is chosen but missing or not runnable, falls back to Parakeet/Whistle without downloading.
        let cohereMissing = SpeechModelPolicy(
            whistleAvailable: true,
            parakeetLinked: true,
            physicalMemory: 4 << 30,
            availableMemory: 2 << 30,
            parakeetInstallation: .verified,
            availableDiskBytes: 2 << 30,
            downloadPlan: ModelPlan([]),
            cohereLinked: true,
            cohereInstallation: .missing
        )
        #expect(cohereMissing.selected(preference: .cohereNano) == .parakeet)
    }

    @Test func cohereCatalogPinMatchesLiveDistContract() throws {
        let cohere = ModelCatalog.cohereNano
        #expect(cohere.id == "cohere-transcribe-2-nano-q4km-v1")
        #expect(cohere.sourceSha256 == "96685bb54510d43e6cd7c729d02931a232466721cc4de3cec5d5d4f3438bcf81")
        #expect(cohere.artifactBytes == 334_728_224)
        #expect(cohere.downloadBytes == 297_453_684)
        let artifact = try #require(cohere.artifacts.first)
        #expect(artifact.name == "cohere-transcribe-2.0-nano-Q4_K_M.gguf")
        #expect(artifact.sha256 == "96685bb54510d43e6cd7c729d02931a232466721cc4de3cec5d5d4f3438bcf81")
        let download = try #require(artifact.download)
        #expect(download.size == 297_453_684)
        #expect(download.sha256 == "6cd765b832c189f93eedbc28c309ec7e38c057d359ca43e955660237a2848ef7")
        #expect(download.url == "https://dist.gocassini.com/models/files/6cd765b832c189f93eedbc28c309ec7e38c057d359ca43e955660237a2848ef7/cohere-transcribe-2.0-nano-Q4_K_M.gguf.zst")
        #expect(ModelCatalog.consented.contains(cohere))
        #expect(ModelCatalog.all.contains(cohere))
        let run = TranscriptProvenance.cohereNanoRun(
            model: ModelCatalog.cohereNanoProvenanceModel,
            revision: ModelCatalog.cohereNanoRevision,
            segmentation: "speech",
            inferenceMs: 120,
            resumedFromMs: 0,
            device: RunDevice(model: "iPhone17,1", system: "iOS 26.0")
        )
        #expect(DocumentInfoFacts.modelName(run, speechModels: ModelCatalog.speechModelNames) == "Cohere Transcribe 2 Nano")
    }

    @Test func metalNeedsFastMatrixMultiplyAndAnOptedInDecoder() {
        #expect(CohereDecoder.shouldUseMetal(preferred: true, supportsMatrixMultiply: { true }))
        #expect(!CohereDecoder.shouldUseMetal(preferred: true, supportsMatrixMultiply: { false }))
        var probed = false
        let useMetal = CohereDecoder.shouldUseMetal(preferred: false) {
            probed = true
            return true
        }
        #expect(!useMetal)
        #expect(!probed)
        #if targetEnvironment(simulator)
        #expect(!CohereDecoder.shouldUseMetal(preferred: true))
        #endif
    }

    @Test func cohereDecoderWithoutLibraryThrowsUnavailable() {
        let files = CohereFiles(model: URL(fileURLWithPath: "/nonexistent/cohere.gguf"))
        #expect(throws: CohereRuntimeError.unavailable) {
            _ = try CohereDecoder(config: CohereConfig(files), libraryURL: nil)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["ZIRMETO_COHERE_TEST_ASSETS"] != nil))
    func nativeModelReportsItsSelectedBackendBeforeLookingUpWords() throws {
        let path = try #require(ProcessInfo.processInfo.environment["ZIRMETO_COHERE_TEST_ASSETS"])
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let files = CohereFiles(model: root.appendingPathComponent(ModelCatalog.cohereNanoModel.name))
        let library = root.appendingPathComponent("runtime/libtranscribe.dylib")
        for preferMetal in [false, true] {
            let decoder = try CohereDecoder(config: CohereConfig(files, preferMetal: preferMetal), libraryURL: library)
            #expect(!decoder.selectedBackend.isEmpty)
            if !preferMetal { #expect(decoder.selectedBackend == "cpu") }
        }
    }

    @Test func cohereWordsPreserveOrderedMixedScriptMandarinUnitsAndPunctuation() throws {
        let raw = CohereRecognizedWords(
            text: "lunch. 越南一碗面。鸡肉 co-working",
            words: [
                CohereRawWord(text: "lunch.", startMs: 15_408, endMs: 15_840),
                CohereRawWord(text: "越", startMs: 29_120, endMs: 29_280),
                CohereRawWord(text: "南", startMs: 29_280, endMs: 29_520),
                CohereRawWord(text: "一", startMs: 30_640, endMs: 30_720),
                CohereRawWord(text: "碗", startMs: 30_720, endMs: 30_880),
                CohereRawWord(text: "面。", startMs: 30_880, endMs: 31_200),
                CohereRawWord(text: "鸡", startMs: 39_540, endMs: 39_780),
                CohereRawWord(text: "肉", startMs: 39_780, endMs: 40_340),
                CohereRawWord(text: "co-working", startMs: 41_800, endMs: 42_300),
            ]
        )
        let decoded = try CohereWords.decodedWords(raw)
        #expect(decoded.map(\.word.text) == ["lunch.", "越", "南", "一", "碗", "面。", "鸡", "肉", "co-working"])
        #expect(decoded.map(\.word.startMs) == [15_408, 29_120, 29_280, 30_640, 30_720, 30_880, 39_540, 39_780, 41_800])
        #expect(decoded.map(\.word.endMs) == [15_840, 29_280, 29_520, 30_720, 30_880, 31_200, 39_780, 40_340, 42_300])
    }
}
