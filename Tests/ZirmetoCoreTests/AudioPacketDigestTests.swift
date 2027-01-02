@testable import ZirmetoCore
import CryptoKit
import Foundation
import Testing

@Suite struct AudioPacketDigestTests {
    private let head = Array("OpusHead".utf8) + [1, 1, 56, 1, 128, 187, 0, 0, 0, 0, 0]

    /** The format's byte stream in one piece, independent of the streaming digest and the page layout. */
    private func expected(_ header: [UInt8], _ packets: [[UInt8]], _ samples: Int64) -> String {
        func length(_ value: Int64) -> [UInt8] {
            (0..<8).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
        }
        var normalized = header
        normalized.replaceSubrange(12...15, with: [0, 0, 0, 0])
        var bytes = Array("org.cassini.opus-packets/1\u{0}H".utf8)
        bytes += length(Int64(header.count))
        bytes += normalized
        for packet in packets {
            bytes.append(UInt8(ascii: "A"))
            bytes += length(Int64(packet.count))
            bytes += packet
        }
        bytes.append(UInt8(ascii: "E"))
        bytes += length(Int64(packets.count))
        bytes += length(samples)
        return OggOpus.hex(Array(SHA256.hash(data: bytes)))
    }

    private func verify(_ sizes: [Int], headerPadding: Int = 0) throws {
        let header = head + [UInt8](repeating: 7, count: headerPadding)
        let packets = sizes.enumerated().map { index, count in
            [UInt8(0xf8)] + [UInt8](repeating: UInt8(truncatingIfNeeded: index), count: count - 1)
        }
        let granule = Int64(packets.count) * 960 - 17
        let stream = OggOpus.Stream(head: header, tags: [], audio: packets, finalGranule: granule, validFraming: true)
        #expect(try stream.digest() == expected(header, packets, granule - 312))
    }

    @Test func theLastPacketAndTheEndRecordStayInOrder() throws {
        // A 19-byte header occupies 28 bytes. A record adds nine bytes to its packet.
        for size in [8154, 8155, 8156, 8182, 8183, 8184] {
            try verify([size])
            try verify([size, 1, 8183, 65536, 255, 256, size])
        }
        try verify([255, 1], headerPadding: 65536)
        try verify([Int](repeating: 47, count: 1000))
    }

    @Test func aFailedFinalGranuleCannotPublishPendingAudio() throws {
        let hasher = try OggOpus.Hasher(head)
        try hasher.add([0xf8, 1])
        #expect(throws: ZirmetoError.self) { try hasher.finish(311) }
        #expect(try hasher.finish(950) == expected(head, [[0xf8, 1]], 638))
    }
}
