import Foundation
import Testing
import ZirmetoCore
@testable import ZirmetoNotebook

/// Android's SpeakerAttributionTest and DiarizationTest, for passages: iOS keeps the transcript in note.json and
/// attributes passages, so the document cases become the ids and words of the passages.
@Suite struct SpeakerAttributionTests {
    func word(_ start: Double, _ end: Double, _ text: String = "w ") -> TimedWord { TimedWord(text: text, start: start, end: end) }
    func passage(_ words: [TimedWord]) -> TranscriptSegment {
        TranscriptSegment(text: words.map(\.text).joined().trimmingCharacters(in: .whitespaces), start: words.first?.start ?? 0,
                          end: words.last?.end ?? 0, words: words)
    }
    func turn(_ start: Double, _ end: Double, _ speaker: String) -> SpeakerTurn { SpeakerTurn(speakerID: speaker, start: start, end: end) }
    func speakers(_ transcript: [TranscriptSegment]) -> [String?] { transcript.flatMap { s in s.words.map { _ in s.speakerID } } }

    // ports: SpeakerAttributionTest#derivingLabelsKeepsASRProvenanceAndWordClock
    @Test func attributionKeepsTheWordsTheirTextAndTheirClock() {
        let words = [word(0, 1, "Hello "), word(1, 2, "Sam. "), word(2, 3, "Hi!")]
        let output = SpeakerAttribution.assign([passage(words)], turns: [turn(0, 1.8, "a"), turn(1.8, 3, "b")])
        #expect(output.map(\.speakerID) == ["a", "b"])
        #expect(output.flatMap(\.words) == words)
        #expect(output.map(\.text) == ["Hello Sam.", "Hi!"])
    }

    /// Stable ids: the first piece of a split passage keeps its id, later pieces get the same derived id every time.
    @Test func aSplitPassageKeepsItsIdAndRerunsGiveTheSameIds() {
        let source = passage([word(0, 1), word(1, 2), word(2, 3)])
        let turns = [turn(0, 1, "a"), turn(1, 2, "b"), turn(2, 3, "a")]
        let first = SpeakerAttribution.assign([source], turns: turns)
        #expect(first.count == 3)
        #expect(first[0].id == source.id)
        #expect(Set(first.map(\.id)).count == 3)
        #expect(SpeakerAttribution.assign([source], turns: turns).map(\.id) == first.map(\.id))
    }

    /// A passage spoken by one speaker is kept as it is, edited text and all.
    @Test func aPassageOfOneSpeakerKeepsItsIdAndItsEditedText() {
        var edited = passage([word(0, 1), word(1, 2)])
        edited.text = "Edited by hand"
        let output = SpeakerAttribution.assign([edited], turns: [turn(0, 5, "a")])
        #expect(output == [{ var s = edited; s.speakerID = "a"; return s }()])
    }

    // ports: SpeakerAttributionTest#eachPassHasItsOwnAnonymousSpeakerIds
    @Test func eachPassHasItsOwnAnonymousSpeakerIds() {
        let turns = [turn(0, 1, "S1"), turn(1, 2, "S2")]
        let prints = [SpeakerPrint(speakerID: "S1", model: "m", vector: [1], speechSeconds: 8)]
        let first = SpeakerAttribution.namespaced(turns: turns, prints: prints, prefix: UUID().uuidString + "_")
        let second = SpeakerAttribution.namespaced(turns: turns, prints: prints, prefix: UUID().uuidString + "_")
        #expect(Set(first.turns.map(\.speakerID)).isDisjoint(with: second.turns.map(\.speakerID)))
        #expect(first.prints[0].speakerID == first.turns[0].speakerID)
    }

    // ports: SpeakerAttributionTest#emptyOrInvalidDetectionsCannotReplaceTheTranscript
    @Test func emptyOrInvalidDetectionsCannotReplaceTheTranscript() {
        var note = Note(title: "Conversation")
        note.transcript = [passage([word(0, 1)])]
        let before = note
        for bad in [[], [turn(10, 0, "a")], [turn(.nan, 1, "a")]] {
            var copy = note
            copy.applySpeakerAnalysis(turns: bad, matches: [:], voiceNames: [:], autoName: false, stamp: VersionStamp(date: .now))
            #expect(copy.transcript == before.transcript)
            #expect(copy.speakers == before.speakers)
            #expect(copy.versions == nil)
            #expect(copy.speakerAnalysisFailure == .empty)
        }
    }

    // ports: DiarizationTest#majorityOverlapWinsAndIdsFollowFirstAppearance
    @Test func majorityOverlapWins() {
        let output = SpeakerAttribution.assign([passage([word(0.1, 0.4), word(0.9, 1.3), word(1.1, 1.5)])],
                                               turns: [turn(0, 1, "x7"), turn(1, 2, "x3")])
        #expect(speakers(output) == ["x7", "x3", "x3"])
    }

    // ports: DiarizationTest#aWordInAGapTakesTheNearestTurn
    @Test func aWordInAGapTakesTheNearestTurn() {
        let output = SpeakerAttribution.assign([passage([word(1.1, 1.2), word(1.7, 1.8)])], turns: [turn(0, 1, "a"), turn(2, 3, "b")])
        #expect(speakers(output) == ["a", "b"])
    }

    // ports: DiarizationTest#noValidTurnsLeavesTheWordsAlone
    @Test func noValidTurnsLeavesTheWordsAlone() {
        let transcript = [passage([word(0, 0.01)])]
        #expect(SpeakerAttribution.assign(transcript, turns: []) == transcript)
        #expect(SpeakerAttribution.assign(transcript, turns: [turn(-1, 0.01, "a"), turn(0.01, 0, "b"), turn(0, 0, "b")]) == transcript)
    }

    // ports: DiarizationTest#disjointTurnsAreSummedPerSpeaker
    @Test func disjointTurnsAreSummedPerSpeaker() {
        let output = SpeakerAttribution.assign([passage([word(0, 0.05), word(0.11, 0.15), word(0.05, 0.3)])],
                                               turns: [turn(0, 0.1, "a"), turn(0.1, 0.2, "b"), turn(0.2, 0.4, "a")])
        #expect(speakers(output) == ["a", "b", "a"])
    }

    // ports: DiarizationTest#overlappingCopiesCannotDoubleCountTheSameSpeaker
    @Test func overlappingCopiesCannotDoubleCountTheSameSpeaker() {
        let turns = [turn(0, 0.4, "a"), turn(0.2, 0.5, "a"), turn(1, 1.6, "b"), turn(1.6, 1.7, "b")]
        let output = SpeakerAttribution.assign([passage([word(0, 0.01), word(1.01, 1.02), word(0, 1.7)])], turns: turns)
        #expect(speakers(output) == ["a", "b", "b"])
    }

    // ports: DiarizationTest#equalOverlapsAndGapTiesAreIndependentOfNativeOrder
    @Test func equalOverlapsAndGapTiesAreIndependentOfTheTurnOrder() {
        let turns = [turn(0, 0.1, "x8"), turn(0.2, 0.3, "x1")]
        let transcript = [passage([word(0, 0.01), word(0.2, 0.21), word(0.05, 0.25), word(0.15, 0.15)])]
        let output = SpeakerAttribution.assign(transcript, turns: turns)
        #expect(output == SpeakerAttribution.assign(transcript, turns: turns.reversed()))
        #expect(speakers(output) == ["x8", "x1", "x8", "x8"])
    }

    /// A passage without words is attributed as a whole.
    @Test func aPassageWithoutWordsIsAttributedAsAWhole() {
        let output = SpeakerAttribution.assign([TranscriptSegment(text: "Imported", start: 0, end: 4)], turns: [turn(0, 1, "a"), turn(1, 4, "b")])
        #expect(output.map(\.speakerID) == ["b"])
    }

    @Test func isolatedSpeechSubtractsOnlyOverlapAndNeverDoubleCounts() {
        let turns = [turn(0, 10, "a"), turn(5, 12, "a"), turn(3, 4, "b"), turn(8, 9, "b")]
        #expect(SpeakerAttribution.isolatedSeconds(speakerID: "a", turns: turns) == 10)
        #expect(SpeakerAttribution.isolatedSeconds(speakerID: "b", turns: turns) == 0)
    }

    @Test func sweepMatchesLinearReferenceAcrossOverlapsGapsTiesAndLargeMeeting() {
        // 1. Tricky mixed fixture: overlapping speakers, gaps, equal-overlap ties, equal-gap ties, zero-length words,
        // and out-of-order words, verified against an explicit O(W*T) reference oracle.
        let turns = [
            turn(0.0, 2.0, "s1"),
            turn(1.5, 3.5, "s2"),
            turn(5.0, 6.0, "s3"),
            turn(6.0, 7.0, "s1"),
            turn(9.0, 10.0, "s2"),
            turn(10.0, 10.5, "s1"),
        ]
        let trickyWords = [
            word(0.2, 0.5),   // s1 only
            word(1.6, 1.9),   // overlap tie s1 vs s2 -> s1 (earlier turn)
            word(1.7, 2.2),   // s2 > s1
            word(4.0, 4.5),   // gap: 0.5 from s2 (end 3.5) vs 0.5 from s3 (start 5.0) -> s2 (earlier)
            word(4.2, 4.7),   // gap: 0.7 from s2 vs 0.3 from s3 -> s3
            word(3.5, 3.5),   // zero-length touching s2 end
            word(5.5, 5.5),   // zero-length inside s3
            word(8.0, 8.0),   // zero-length equidistant between s1 (end 7) and s2 (start 9) -> s1
            word(0.1, 0.2),   // out-of-order word
            word(12.0, 12.5), // after all turns -> last turn s1
        ]
        let expectedTricky = ["s1", "s1", "s2", "s2", "s3", "s2", "s3", "s1", "s1", "s1"]
        let attributed = SpeakerAttribution.assign([passage(trickyWords)], turns: turns)
        #expect(speakers(attributed) == expectedTricky)

        let diarTurns = turns.map {
            DiarizerTurn(Int64(($0.start * 1000).rounded()), Int64(($0.end * 1000).rounded()),
                         Int($0.speakerID.dropFirst())! - 1)
        }
        let diarWords = trickyWords.map {
            Word("", Int64(($0.start * 1000).rounded()), Int64(($0.end * 1000).rounded()), $0.text)
        }
        let diarAssigned = Diarization.assign(diarWords, turns: diarTurns, prefix: "s", stableIds: true)
        #expect(diarAssigned.map(\.speaker) == expectedTricky)

        // 2. Large synthetic meeting: 20,000 words x 4,000 turns (deterministic, O(W + T) sweep).
        let turnCount = 4_000
        let wordsPerTurn = 5 // 20,000 words total
        var largeTurns: [SpeakerTurn] = []
        largeTurns.reserveCapacity(turnCount)
        var largeDiarTurns: [DiarizerTurn] = []
        largeDiarTurns.reserveCapacity(turnCount)
        var largeWords: [TimedWord] = []
        largeWords.reserveCapacity(turnCount * wordsPerTurn)
        var largeDiarWords: [Word] = []
        largeDiarWords.reserveCapacity(turnCount * wordsPerTurn)
        var expectedSpeakers: [String] = []
        expectedSpeakers.reserveCapacity(turnCount * wordsPerTurn)

        for i in 0..<turnCount {
            let slot = i % 4
            let speaker = "spk_\(slot + 1)"
            let startSec = Double(i) * 2.0
            let endSec = startSec + 1.8 // 0.2 s gap between consecutive turns
            largeTurns.append(turn(startSec, endSec, speaker))
            largeDiarTurns.append(DiarizerTurn(Int64(i * 2_000), Int64(i * 2_000 + 1_800), slot))
            for w in 0..<wordsPerTurn {
                let wStart = startSec + Double(w) * 0.35
                let wEnd = wStart + 0.30
                largeWords.append(word(wStart, wEnd, "w "))
                largeDiarWords.append(Word("", Int64(i * 2_000 + w * 350), Int64(i * 2_000 + w * 350 + 300), "w"))
                expectedSpeakers.append(speaker)
            }
        }

        let largeAttributed = SpeakerAttribution.assign([passage(largeWords)], turns: largeTurns)
        #expect(speakers(largeAttributed) == expectedSpeakers)
        let largeDiarAssigned = Diarization.assign(largeDiarWords, turns: largeDiarTurns, prefix: "spk_", stableIds: true)
        #expect(largeDiarAssigned.map(\.speaker) == expectedSpeakers)
    }
}
