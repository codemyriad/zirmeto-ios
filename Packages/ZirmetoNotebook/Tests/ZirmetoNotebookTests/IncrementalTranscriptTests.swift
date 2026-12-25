import ZirmetoCore
import Testing
@testable import ZirmetoNotebook

/// Android's IncrementalTranscriptTest, one to one. The restore case round-trips the typed state; the checkpoint.json
/// codec of `recognition.chunks` comes with CheckpointState version 2.
@Suite struct IncrementalTranscriptTests {
    let rate = Limits.asrRate

    final class Calls<T> { var values: [T] = [] }

    /// A word per second, encoded in the audio itself so placement and borrowed-buffer handling are checked
    /// independently of the window's reported offset.
    func perSecond(_ speaker: String, _ calls: Calls<Int64>) -> (PcmAudio, Int64) throws -> Transcript {
        let rate = self.rate
        return { audio, start in
            calls.values.append(start)
            return Transcript((0..<(audio.samples.count / rate)).map { second in
                Word(speaker, Int64(second) * 1000, Int64(second) * 1000 + 600, "word\(Int(audio.samples[second * rate]))")
            })
        }
    }

    // ports: IncrementalTranscriptTest#publishesBeforeEndAndReconcilesOverlapsOnRecordingClock
    @Test func publishesBeforeEndAndReconcilesOverlapsOnRecordingClock() throws {
        let calls = Calls<Int64>()
        let pipeline = try IncrementalTranscript(recognize: perSecond("spk_1", calls))
        var borrowed = [Float](repeating: 0, count: rate)
        var reports: [(Int64, [Word])] = []
        for second in 0..<70 {
            for i in borrowed.indices { borrowed[i] = Float(second) }
            try pipeline.accept(borrowed, count: borrowed.count) { done, words in reports.append((done, words)) }
            if second == 25 { #expect(reports.isEmpty) }
            if second == 26 {
                #expect(reports.count == 1)
                #expect(reports.first?.0 == 27_000)
                #expect(reports.first?.1.count == 27)
            }
        }
        for i in borrowed.indices { borrowed[i] = -1 }
        let result = try pipeline.finish()
        #expect(calls.values == [0, 25_000, 50_000])
        #expect(result.words.map(\.text) == (0..<70).map { "word\($0)" })
        #expect(result.words.map(\.startMs) == (0..<70).map { Int64($0) * 1000 })
        // Later merges must not mutate lists already delivered to the UI.
        #expect(reports.first?.1.count == 27)
    }

    // ports: IncrementalTranscriptTest#exactWindowDoesNotRecognizeTheRetainedOverlapAgain
    @Test func exactWindowDoesNotRecognizeTheRetainedOverlapAgain() throws {
        let calls = Calls<Int>()
        let pipeline = try IncrementalTranscript { _, _ in calls.values.append(1); return Transcript([]) }
        try pipeline.accept([Float](repeating: 0, count: 27 * rate), count: 27 * rate)
        _ = try pipeline.finish()
        #expect(calls.values.count == 1)
    }

    // ports: IncrementalTranscriptTest#shortAndEmptyInputsFlushOnlyRealAudio
    @Test func shortAndEmptyInputsFlushOnlyRealAudio() throws {
        for count in [0, 17, rate * 3 + 11] {
            let sizes = Calls<Int>()
            let pipeline = try IncrementalTranscript { audio, _ in sizes.values.append(audio.samples.count); return Transcript([]) }
            try pipeline.accept([Float](repeating: 0, count: count), count: count)
            _ = try pipeline.finish()
            #expect(sizes.values == (count == 0 ? [] : [count]))
        }
    }

    /// Android interrupts the thread; iOS cancels the task.
    // ports: IncrementalTranscriptTest#cancellationStopsBeforeRecognition
    @Test func cancellationStopsBeforeRecognition() async {
        let rate = self.rate
        let (error, calls) = await Task { () -> ((any Error)?, Int) in
            let calls = Calls<Int>()
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                let pipeline = try IncrementalTranscript { _, _ in calls.values.append(1); return Transcript([]) }
                try pipeline.accept([Float](repeating: 0, count: 27 * rate), count: 27 * rate)
                return (nil, calls.values.count)
            } catch {
                return (error, calls.values.count)
            }
        }.value
        #expect(error is CancellationError, "Cancelled audio must not start inference")
        #expect(calls == 0)
    }

    // ports: IncrementalTranscriptTest#restoredBorrowedBufferTailContinuesWithoutRepeatingCompletedWindows
    @Test func restoredBorrowedBufferTailContinuesWithoutRepeatingCompletedWindows() throws {
        let calls = Calls<Int64>()
        let recognize = perSecond("voice", calls)
        let audio = (0..<(70 * rate)).map { Float($0 / rate) }
        let original = try IncrementalTranscript(recognize: recognize)
        let split = 27 * rate + 177
        try original.accept(Array(audio[0..<split]), count: split)
        let saved = original.checkpoint()
        #expect(original.doneMs == 27000)
        let restored = try IncrementalTranscript(restored: saved, recognize: recognize)
        #expect(restored.positionSamples == Int64(split))
        try restored.accept(Array(audio[split...]), count: audio.count - split)
        let result = try restored.finish()
        #expect(calls.values == [0, 25000, 50000])
        #expect(result.words.map(\.text) == (0..<70).map { "word\($0)" })
    }

    @Test func seamSplicePreservesPhoneShiftedWordsSplitReadingsAndClampedBoundaries() throws {
        func runTwoWindows(_ first: [Word], _ second: [Word]) throws -> [Word] {
            var index = 0
            let pipeline = try IncrementalTranscript { _, offsetMs in
                let current = index == 0 ? first : second
                index += 1
                return Transcript(current.map { $0.with(startMs: $0.startMs - offsetMs, endMs: $0.endMs - offsetMs) })
            }
            let silence = [Float](repeating: 0, count: rate)
            for _ in 0..<28 {
                try pipeline.accept(silence, count: silence.count)
            }
            let transcript = try pipeline.finish()
            #expect(index == 2)
            return transcript.words
        }

        // Closer non-overlapping anchor ("stop", 150 ms shift) must still beat an earlier anchor ("do") so "not" is never dropped.
        let doNotStop = try runTwoWindows(
            [Word("source", 25_200, 25_300, "do"), Word("source", 25_500, 25_600, "not"), Word("source", 25_900, 26_000, "stop")],
            [Word("source", 25_210, 25_310, "do"), Word("source", 26_050, 26_150, "stop")]
        )
        #expect(doNotStop.map(\.text) == ["do", "not", "stop"])

        // Shifted single word before a long word spanning the cut: "yes" must be kept once, never dropped.
        let shiftedBeforeLong = try runTwoWindows(
            [Word("source", 25_600, 25_800, "yes")],
            [Word("source", 25_380, 25_580, "yes"), Word("source", 25_580, 26_800, "internationalization")]
        )
        #expect(shiftedBeforeLong.map(\.text) == ["yes", "internationalization"])

        // Short word shifted 220 ms on the same side of the cut must not double (matches Android #294).
        let shiftedYeah = try runTwoWindows(
            [Word("source", 26_100, 26_220, "Yeah.")],
            [Word("source", 26_320, 26_440, "Yeah.")]
        )
        #expect(shiftedYeah.map(\.text) == ["Yeah."])

        // Phone-shifted overlapping copy >200 ms apart ("stopwatch") deduplicates once.
        let stopwatch = try runTwoWindows(
            [Word("source", 25_368, 25_448, "of"), Word("source", 25_448, 25_928, "stopwatch.")],
            [Word("source", 25_668, 26_228, "Stopwatch"), Word("source", 26_228, 26_388, "that")]
        )
        #expect(stopwatch.map { SeamMerge.normalize($0.text) } == ["of", "stopwatch", "that"])

        // Split reading ("ahead" vs "a head") takes one whole reading, never both.
        let split = try runTwoWindows(
            [Word("source", 25_300, 25_500, "that"), Word("source", 25_800, 26_240, "ahead")],
            [Word("source", 25_310, 25_500, "that"), Word("source", 25_840, 25_920, "a"),
             Word("source", 25_920, 26_280, "head"), Word("source", 26_500, 26_800, "after")]
        )
        #expect(split.map(\.text) == ["that", "a", "head", "after"])

        let splitAlone = try runTwoWindows(
            [Word("source", 25_800, 26_240, "ahead")],
            [Word("source", 25_840, 25_920, "a"), Word("source", 25_920, 26_280, "head")]
        ).map(\.text)
        #expect([["ahead"], ["a", "head"]].contains(splitAlone), "\(splitAlone)")

        // Shifted adjacent phrase deduplicates once via shift-consistency support.
        let shifted = try runTwoWindows(
            [Word("source", 25_400, 25_500, "I"), Word("source", 25_500, 25_660, "can"),
             Word("source", 25_660, 25_820, "pass"), Word("source", 25_820, 25_980, "it")],
            [Word("source", 25_960, 26_120, "pass"), Word("source", 26_120, 26_280, "it"),
             Word("source", 26_280, 26_440, "to")]
        )
        #expect(shifted.map(\.text) == ["I", "can", "pass", "it", "to"])

        // Zero-length copy clamped at the 27 s overlap end yields to the later window's copy with duration.
        let clamped = try runTwoWindows(
            [Word("source", 24_300, 24_500, "before"), Word("source", 27_000, 27_000, "final")],
            [Word("source", 26_800, 26_950, "final"), Word("source", 27_100, 27_300, "after")]
        )
        #expect(clamped == [
            Word("source", 24_300, 24_500, "before"),
            Word("source", 26_800, 26_950, "final"),
            Word("source", 27_100, 27_300, "after"),
        ])
    }
}
