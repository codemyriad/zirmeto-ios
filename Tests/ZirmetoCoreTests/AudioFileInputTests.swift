import Foundation
import Testing
@testable import ZirmetoCore

private final class CancelAfterFirstAudioPage: ByteSink {
    private var pages = 0

    func write(_ bytes: [UInt8]) {
        pages += 1
        if pages == 3 { withUnsafeCurrentTask { $0?.cancel() } }
    }
}

@Suite struct AudioFileInputTests {
    private func recording(_ sizes: [Int]) throws -> [UInt8] {
        let tags = ZirmetoDocument.tagsPacket(["TITLE=Input"])
        let packets: [[UInt8]] = sizes.enumerated().map { index, length in
            var packet = [UInt8](repeating: UInt8(truncatingIfNeeded: index), count: length)
            packet[0] = 0xF8
            return packet
        }
        let audio = OggOpus.Stream(head: opusHead, tags: tags, audio: packets,
                                   finalGranule: Int64(sizes.count) * 960 - 13, validFraming: true)
        return try OggOpus.mux(audio, tags: tags, serial: 17)
    }

    @Test func scanAndRewriteMatchAcrossShortAndSplitPages() throws {
        let sizes = [1, 254, 255, 256, 4095, 8192, 16383, 32768, 65025, 65536, 3]
        let bytes = try recording(sizes + Array(sizes.reversed()))
        try withTemporaryDirectory { folder in
            let url = folder.appendingPathComponent("input.opus")
            try Data(bytes).write(to: url)
            let expected = try OggOpus.scan(ArraySource(bytes))
            let actual = try OggOpus.scan(url)
            #expect(try actual.digest() == expected.digest())
            #expect(actual.sampleCount == expected.sampleCount)
            #expect(actual.finalGranule == expected.finalGranule)
            let out = folder.appendingPathComponent("output.opus")
            let tags = ZirmetoDocument.tagsPacket(["TITLE=New"])
            let reference = ArraySink()
            try OggOpus.rewrite(ArraySource(bytes), tags: tags, to: reference, serial: 42)
            try OggOpus.rewrite(url, tags: tags, to: out, serial: 42)
            #expect(try Data(contentsOf: out) == Data(reference.bytes))

            var bad = bytes
            bad[bad.count - 1] ^= 1
            try Data(bad).write(to: url)
            let damaged = try OggOpus.scan(url)
            #expect(!damaged.validFraming)
            #expect(throws: ZirmetoError.self) { try damaged.digest() }
            #expect(throws: ZirmetoError.self) { try OggOpus.rewrite(FileSource(url), tags: tags, to: ArraySink()) }
            try Data(bytes.dropLast()).write(to: url)
            #expect(throws: ZirmetoError.self) { try OggOpus.scan(url) }
        }
    }

    @Test func aFailedScanLeavesUnreadBytesWithTheFile() throws {
        var bytes = try recording([255, 65536, 254, 65536, 3])
        let first = OggOpus.Reader(ArraySource(bytes))
        let head = try #require(try first.page())
        let tags = try #require(try first.page())
        let start = head.count + tags.count
        bytes[start] = 0 // The bad capture is detected after reading exactly the next 27 bytes.
        try withTemporaryDirectory { folder in
            let url = folder.appendingPathComponent("broken.opus")
            try Data(bytes).write(to: url)
            let file = try FileSource(url)
            #expect(throws: ZirmetoError.self) { try OggOpus.scan(file) }
            var tail: [UInt8] = []
            var scratch = [UInt8](repeating: 0, count: 65537)
            while true {
                let n = try scratch.withUnsafeMutableBufferPointer {
                    try file.read(into: $0.baseAddress!, count: $0.count)
                }
                if n == 0 { break }
                tail += scratch.prefix(n)
            }
            #expect(tail == Array(bytes.dropFirst(start + 27)))
        }
    }

    @Test func cancellingTheRewriteStopsEvenWhenTheNextPageIsInMemory() async throws {
        let bytes = try recording([3, 3, 3, 3, 3])
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(bytes).write(to: url)
        let task = Task {
            try OggOpus.rewrite(FileSource(url), tags: ZirmetoDocument.tagsPacket([]), to: CancelAfterFirstAudioPage())
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
