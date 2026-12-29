import Foundation
import Synchronization
import Testing
import ZirmetoEngine
import ZirmetoWhistle
@testable import ZirmetoInference
@testable import ZirmetoNotebook

@Suite struct OnnxEmbeddingProviderTests {
    /// Builds a minimal valid SentencePiece `ModelProto` protobuf binary for deterministic unit testing.
    private static func makeMinimalModelProto() -> Data {
        var out = Data()

        func appendVarint(_ value: UInt64, to data: inout Data) {
            var v = value
            while true {
                var byte = UInt8(v & 0x7F)
                v >>= 7
                if v != 0 { byte |= 0x80 }
                data.append(byte)
                if v == 0 { break }
            }
        }

        func appendLengthDelimited(field: UInt64, payload: Data, to data: inout Data) {
            appendVarint((field << 3) | 2, to: &data)
            appendVarint(UInt64(payload.count), to: &data)
            data.append(payload)
        }

        let pieces: [(String, Float, Int)] = [
            ("<pad>", 0, 3),
            ("<eos>", 0, 3),
            ("<bos>", 0, 3),
            ("<unk>", 0, 2),
            ("\u{2581}", -10, 1),
            ("a", -5, 1),
            ("b", -5, 1),
            ("\u{2581}hello", 1, 1),
        ]
        for (text, score, type) in pieces {
            var pieceData = Data()
            appendLengthDelimited(field: 1, payload: Data(text.utf8), to: &pieceData)
            appendVarint((2 << 3) | 5, to: &pieceData)
            var bits = score.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { pieceData.append(contentsOf: $0) }
            appendVarint((3 << 3) | 0, to: &pieceData)
            appendVarint(UInt64(type), to: &pieceData)
            appendLengthDelimited(field: 1, payload: pieceData, to: &out)
        }

        var trainer = Data()
        appendVarint((35 << 3) | 0, to: &trainer)
        appendVarint(1, to: &trainer)
        appendVarint((40 << 3) | 0, to: &trainer)
        appendVarint(3, to: &trainer)
        appendLengthDelimited(field: 2, payload: trainer, to: &out)

        var norm = Data()
        appendVarint((3 << 3) | 0, to: &norm)
        appendVarint(1, to: &norm)
        appendLengthDelimited(field: 3, payload: norm, to: &out)

        return out
    }

    @Test func passageTokenCountReusesCachedTokenizerAcrossCallsUntilUnload() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("zirmeto-ort-tok-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let rev = String(repeating: "a", count: 64)
        let modelDir = root
            .appendingPathComponent(ModelDescriptor.modelsDirectory, isDirectory: true)
            .appendingPathComponent(SemanticSearchContract.mobileModelDistID, isDirectory: true)
            .appendingPathComponent(rev, isDirectory: true)
        try FileManager.default.createDirectory(at: modelDir, withIntermediateDirectories: true)

        let protoData = Self.makeMinimalModelProto()
        try protoData.write(to: modelDir.appendingPathComponent("tokenizer.model"))
        try Data("stub".utf8).write(to: modelDir.appendingPathComponent("model_quantized.onnx"))
        try Data("notice".utf8).write(to: modelDir.appendingPathComponent(ModelDescriptor.noticeFile))

        // External weights are required before the int8 model is considered installed.
        #expect(EmbeddingModelLocator(modelsRoot: root).locate() == nil)

        try Data("weights".utf8).write(to: modelDir.appendingPathComponent("model_quantized.onnx_data"))
        let located = try #require(EmbeddingModelLocator(modelsRoot: root).locate())
        #expect(located.revision == rev)
        #expect(located.modelPath.hasSuffix("/model_quantized.onnx"))

        let loadCount = Mutex(0)
        let provider = OnnxEmbeddingProvider(
            locator: EmbeddingModelLocator(modelsRoot: root),
            loadTokenizer: { url in
                loadCount.withLock { $0 += 1 }
                return try SentencePieceTokenizer(contentsOf: url)
            }
        )

        // Multiple cold token counts must load the tokenizer exactly once.
        for i in 0..<5 {
            let count = await provider.passageTokenCount("hello \(i)")
            #expect(count > 0)
        }
        #expect(loadCount.withLock { $0 } == 1)

        // After unload(), the next count reloads once and reuses it again.
        await provider.unload()
        _ = await provider.passageTokenCount("hello again")
        _ = await provider.passageTokenCount("hello third")
        #expect(loadCount.withLock { $0 } == 2)
    }

    /// Search may ask while the launch still checks the files, which are not used before that.
    @Test func aRevisionIsNotInstalledUntilItsFilesAreVerified() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("zirmeto-ort-verified-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let base = root
            .appendingPathComponent(ModelDescriptor.modelsDirectory, isDirectory: true)
            .appendingPathComponent(SemanticSearchContract.mobileModelDistID, isDirectory: true)
        let pinned = String(repeating: "a", count: 64), other = String(repeating: "b", count: 64)
        for revision in [pinned, other] {
            let directory = base.appendingPathComponent(revision, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for name in ["tokenizer.model", "model_quantized.onnx", "model_quantized.onnx_data", ModelDescriptor.noticeFile] {
                try Data("stub".utf8).write(to: directory.appendingPathComponent(name))
            }
        }
        let checked = Mutex<Set<String>>([])
        let isVerified: @Sendable (String) -> Bool = { revision in checked.withLock { $0.contains(revision) } }
        let locator = EmbeddingModelLocator(modelsRoot: root, isVerified: isVerified)
        let provider = OnnxEmbeddingProvider(modelsRoot: root, isVerified: isVerified)
        #expect(locator.locate() == nil)
        #expect(await provider.modelRevision() == nil)
        #expect(try await provider.embedQuery("budget") == nil, "the stub files are not loaded")

        checked.withLock { _ = $0.insert(pinned) }
        #expect(locator.locate()?.revision == pinned, "another revision beside it stays unused")
    }

    @Test func precomputerAcquiresAndReleasesAudioWorkLeaseOnRunOnce() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zirmeto-precomp-lease-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        final class NoopCheckpoints: CheckpointStoring, Sendable {
            func load(_ noteID: UUID) throws -> CheckpointState? { nil }
            func save(_ state: CheckpointState, for noteID: UUID) throws {}
            func discard(_ noteID: UUID) throws {}
            func exists(_ noteID: UUID) -> Bool { false }
        }

        let events = Mutex<[String]>([])
        let budget = NativeBudget()
        let precomputer = CAFPrefixPrecomputer(
            checkpoints: NoopCheckpoints(),
            budget: budget,
            mode: { .transcribeWhileRecording },
            engine: {
                .whistle(.init(
                    acceptance: {
                        WhistleCapability(
                            arm64: true,
                            operatingSystemSupported: true,
                            cpuSupported: true,
                            bundleVerified: true,
                            pipelineAccepted: true,
                            deviceAccepted: true
                        )
                    },
                    backend: .live,
                    skipBundleVerification: true
                ))
            },
            pressure: PrecomputePressure(
                isAppActive: { true },
                thermalState: { .nominal },
                availableMemory: { 2 << 30 },
                hasForegroundSavedJob: { false },
                physicalMemory: { 8 << 30 }
            ),
            onBeginAudioWork: { events.withLock { $0.append("begin") } },
            onEndAudioWork: { events.withLock { $0.append("end") } }
        )

        // Non-existent CAF makes followWhistle exit immediately, exercising the acquire + release lifecycle.
        let missingCAF = dir.appendingPathComponent("missing.caf")
        await precomputer.runOnce(noteID: UUID(), captureURL: missingCAF)

        #expect(events.withLock { $0 } == ["begin", "end"])
        #expect(!budget.isHeld)
    }
}
