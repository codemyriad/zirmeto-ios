import Testing
import ZirmetoCore
@testable import ZirmetoInference

struct SpeakerWindowWordsTests {
    @Test func aWordInTheOverlapIsClippedTwiceAndThePreviousSpeakerIsCleared() {
        let selection = SpeakerWindowWords([
            Word("A", 0, 25_190, "early"),
            Word("B", 25_000, 28_000, "both", lowConfidenceSpeaker: true),
            Word("C", 27_190, 28_100, "late"),
        ])
        #expect(selection.overlapping(startMs: 0, endMs: 27_190) == [
            Word("", 0, 25_190, "early"), Word("", 25_000, 27_190, "both"),
        ])
        #expect(selection.overlapping(startMs: 25_190, endMs: 52_380) == [
            Word("", 0, 2_810, "both"), Word("", 2_000, 2_910, "late"),
        ])
    }

    @Test func aLaterWordInTheTranscriptCanBeEarlierInTheAudio() {
        let words = [
            Word("A", 120, 122, "a"), Word("B", 200, 201, "b"),
            Word("A", 205, 400, "c"), Word("B", 200, 206, "私"),
            Word("B", 16, 16, "."), Word("C", 14, 364, "è"),
            Word("A", 15, 17, "🌿"), Word("C", 95, 98, "d"),
        ]
        for input in [words, Array(words.reversed()), []] {
            let selection = SpeakerWindowWords(input)
            for start in [Int64(0), 16, 90, 120, 180, 364, 401, 405, 0, 14] {
                let end = start + 35
                let expected = fullScan(input, start: start, end: end)
                #expect(selection.overlapping(startMs: start, endMs: end) == expected)
            }
        }
    }

    @Test func aWindowCanReachBothSidesOfAPassageBoundary() {
        for count in [63, 64, 65, 257] {
            var words = (0..<count).map { i in
                let t = Int64(i * 500)
                return Word("old", t, t + 450, "w\(i)")
            }
            words[0] = Word("A", 0, 130_000, "long")
            words[count - 1] = Word("B", 15_900, 16_200, "reply")
            for input in [words, Array(words.reversed())] {
                let selection = SpeakerWindowWords(input)
                for start in [Int64(15_900), 0, 63_900, 95_000, 130_000] {
                    let end = start + 27_190
                    let expected = fullScan(input, start: start, end: end)
                    #expect(selection.overlapping(startMs: start, endMs: end) == expected)
                }
            }
        }
    }

    private func fullScan(_ words: [Word], start: Int64, end: Int64) -> [Word] {
        words.filter { $0.endMs > start && $0.startMs < end }.map {
            Word("", max($0.startMs, start) - start, min($0.endMs, end) - start, $0.text)
        }
    }
}
