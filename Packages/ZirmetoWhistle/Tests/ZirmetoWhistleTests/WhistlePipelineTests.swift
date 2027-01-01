import Foundation
import Testing
@testable import ZirmetoWhistle

@Suite struct WhistlePipelineTests {
    @Test func validFullScalePCMRetainsFIRRingingAndPassesTheNativeInputContract() throws {
        var resampler = try WhistleResampler(rate: 48000)
        let pcm = resampler.feed([Float](repeating: Float(Int16.max) / 32768, count: 512), final: true)
        let peak = try #require(pcm.max())
        #expect(peak > 1.08, "The pinned FIR can overshoot full scale")
        try WhistleRuntime.validatePCM(pcm)
        let invalidInputs: [[Float]] = [[], [.nan], [.infinity], [-.infinity], [Float](repeating: 0, count: 240129)]
        for invalid in invalidInputs {
            #expect(throws: WhistleError.invalidInput) { try WhistleRuntime.validatePCM(invalid) }
        }
        try WhistleRuntime.validatePCM([Float](repeating: 0, count: 240128))
    }

    @Test func resamplingIsChunkInvariantAndRetainsOnlyTheFIRTail() throws {
        let input = (0..<48001).map { Float(sin(Double($0)*0.043))*0.4 }
        var whole = try WhistleResampler(rate: 48000)
        let expected = whole.feed(input, final: true)
        var streaming = try WhistleResampler(rate: 48000)
        var actual: [Float] = []
        for start in stride(from: 0, to: input.count, by: 721) {
            actual += streaming.feed(Array(input[start..<min(start+721,input.count)]))
        }
        actual += streaming.feed([], final: true)
        #expect(actual == expected)
        #expect(actual.count == 16001)
        #expect(throws: WhistleError.self) { _ = try WhistleResampler(rate: 44100) }
        var passthrough = try WhistleResampler(rate: 16000)
        #expect(passthrough.feed(input, final: true) == input)
    }
    @Test func gateUsesDesktopVotesHysteresisAndSilenceBoundary() throws {
        var gate = WhistleSpeechGate(), frame = 0
        let result = gate.feed([Float](repeating: 0, count: 512*21)) { _ in
            defer { frame += 1 }; return frame < 2 ? 0.7 : 0.1
        }
        #expect(result.count == 1)
        #expect(result.first?.startSample == 0)
        #expect(result.first?.endSample == 10752)
        #expect(result.first?.reason == "silence")
        #expect(gate.flush().isEmpty)
    }
    @Test func earliestCloseMatchesTheDetectorAfterRestoringAPartialFrame() throws {
        let frame = [Float](repeating: 0, count: 512)
        var idle = WhistleSpeechGate()
        #expect(idle.samplesUntilPossibleClose == nil)
        _ = idle.feed(frame) { _ in 1 }
        #expect(idle.samplesUntilPossibleClose == nil)

        // Ordinary silence, a short break around 14 s and the hard 15 s bound.
        for (speech, quiet, reason) in [(2, 0, "silence"), (71, 16, "silence"), (90, 18, "silence"),
                                        (433, 3, "durationPause"), (438, 1, "durationPause"),
                                        (467, 0, "durationLimit"), (468, 0, "durationLimit")] {
            for tail in [0, 1, 287, 511] {
                var gate = WhistleSpeechGate()
                let voice = gate.feed([Float](repeating: 0, count: 512 * speech)) { _ in 1 }
                let gap = gate.feed([Float](repeating: 0, count: 512 * quiet + tail)) { _ in 0 }
                #expect(voice.isEmpty && gap.isEmpty)
                let data = try PropertyListEncoder().encode(gate)
                var restored = try PropertyListDecoder().decode(WhistleSpeechGate.self, from: data)
                let more = try #require(restored.samplesUntilPossibleClose)
                #expect(more == gate.samplesUntilPossibleClose)
                if speech == 71 { #expect(more == 1_536 - tail) }
                let partial = restored.feed([Float](repeating: 0, count: more - 1)) { _ in 0 }
                #expect(partial.isEmpty)
                #expect(restored.samplesUntilPossibleClose == 1)
                let result = restored.feed([0]) { _ in 0 }
                #expect(result.count == 1)
                #expect(result.first?.reason == reason)
                #expect(result.first?.endSample == 512 * (speech + quiet) + tail + more)
                #expect(restored.samplesUntilPossibleClose == nil)
            }
        }
    }

    @Test func gateBoundsAnUnbrokenSpeechSegmentAtTheDesktopFrameBoundary() {
        var gate = WhistleSpeechGate()
        let result = gate.feed([Float](repeating: 0.1, count: 512*469)) { _ in 1 }
        #expect(result.count == 1)
        #expect(result.first?.endSample == 240128)
        #expect(result.first?.reason == "durationLimit")
        #expect(gate.retainedStart >= 235008)
    }
    @Test func binaryIdentityPinsPayloadRatherThanMutableSigningTail() throws {
        var image = Data(repeating: 0, count: 320)
        func put(_ value: UInt32, _ at: Int) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { image.replaceSubrange(at..<at+4, with: $0) }
        }
        put(0xfeedfacf,0); put(0x100000c,4); put(6,12); put(1,16); put(152,20)
        put(0x19,32); put(152,36); put(1,96)
        put(16,144); put(192,152); put(0x80000400,168)
        let before = try WhistleBinaryIdentity.digest(image)
        image[319] = 91
        #expect(try WhistleBinaryIdentity.digest(image) == before)
        image[192] = 1
        #expect(try WhistleBinaryIdentity.digest(image) != before)
        put(UInt32.max,152)
        #expect(throws: WhistleError.self) { try WhistleBinaryIdentity.digest(image) }
        #expect(throws: WhistleError.self) { try WhistleBinaryIdentity.digest(Data()) }
    }

    @Test func binaryIdentityDistinguishesEncryptionFromMalformedImagesWithoutAcceptingIt() throws {
        var image = Data(repeating: 0, count: 320)
        func put(_ value: UInt32, _ at: Int) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { image.replaceSubrange(at..<at+4, with: $0) }
        }
        put(0xfeedfacf, 0); put(0x100000c, 4); put(6, 12); put(2, 16); put(176, 20)
        put(0x19, 32); put(152, 36); put(1, 96)
        put(16, 144); put(224, 152); put(0x80000400, 168)
        put(0x2c, 184); put(24, 188); put(224, 192); put(16, 196)
        _ = try WhistleBinaryIdentity.digest(image)
        put(1, 200)
        #expect(throws: WhistleError.encryptedRuntime) { try WhistleBinaryIdentity.digest(image) }
        put(16, 188) // A truncated encryption command remains a malformed image, not an accepted exception.
        #expect(throws: WhistleError.integrity) { try WhistleBinaryIdentity.digest(image) }
    }
}
