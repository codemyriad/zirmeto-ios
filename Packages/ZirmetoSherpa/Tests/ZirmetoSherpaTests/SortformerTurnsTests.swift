import Foundation
import Testing
import ZirmetoNotebook
@testable import ZirmetoSherpa

@Suite struct SortformerTurnsTests {
    @Test func aLaterTurnCanConfirmAnEarlyReplyWithoutUsingItForVoiceMatching() {
        var file = SortformerTurns(restored: [], policy: .shortReplies)
        let early = file.add([DiarizerSegment(start: 0, end: 0.25, speaker: 1),
                              DiarizerSegment(start: 1, end: 1.25, speaker: 2)],
                             durationMs: 28_000, startMs: 0)
        #expect(early.isEmpty)
        #expect(file.turns.isEmpty)
        let late = file.add([DiarizerSegment(start: 2, end: 3, speaker: 1)], durationMs: 28_000, startMs: 26_000)
        #expect(late == [DiarizerTurn(2_000, 3_000, 1)])
        #expect(file.turns == [DiarizerTurn(0, 250, 1), DiarizerTurn(28_000, 29_000, 1)])
    }

    @Test func theNativeThresholdIsStrictAndUsesTheUnroundedDuration() {
        var file = SortformerTurns(restored: [], policy: .shortReplies)
        let input = [DiarizerSegment(start: 0, end: 0.3, speaker: 0),
                     DiarizerSegment(start: 0, end: Float(0.3).nextUp, speaker: 1)]
        let forPrints = file.add(input, durationMs: 1_000, startMs: 0)
        #expect(forPrints == [DiarizerTurn(0, 300, 1)])
        #expect(file.turns == forPrints)

        // At this offset a Float holding 27.3 is slightly below 27 + 0.3.
        // Its next representable neighbour is above it. Both truncate to 27,300 ms.
        var late = SortformerTurns(restored: [], policy: .shortReplies)
        let boundary = [DiarizerSegment(start: 27, end: 27.3, speaker: 0),
                        DiarizerSegment(start: 27, end: Float(27.3).nextUp, speaker: 1)]
        _ = late.add(boundary, durationMs: 28_000, startMs: 0)
        #expect(late.turns == [DiarizerTurn(27_000, 27_300, 1)])
    }

    @Test func onlySurvivingTurnsCanConfirmASpeakerEvenIfTheOverlapShortensThem() {
        var file = SortformerTurns(restored: [], policy: .shortReplies)
        let input = [DiarizerSegment(start: 0, end: 0.25, speaker: 0),
                     DiarizerSegment(start: 1, end: 1.25, speaker: 1),
                     DiarizerSegment(start: 26.875, end: 27.5, speaker: 0),
                     DiarizerSegment(start: 27.5, end: 28, speaker: 1)]
        _ = file.add(input, durationMs: 28_000, startMs: 0)
        _ = file.add([], durationMs: 28_000, startMs: 26_000)
        #expect(file.turns == [DiarizerTurn(0, 250, 0), DiarizerTurn(26_875, 27_000, 0)])
    }

    /// The diarizer that follows a recording is closed at every pause: a reply from before it still waits for a turn.
    @Test func aReplyBeforeASaveIsConfirmedByATurnAfterTheRestore() throws {
        var file = SortformerTurns(restored: [], policy: .shortReplies)
        _ = file.add([DiarizerSegment(start: 0, end: 0.25, speaker: 1), DiarizerSegment(start: 1, end: 5, speaker: 0)],
                     durationMs: 27_190, startMs: 0)
        #expect(file.turns == [DiarizerTurn(1_000, 5_000, 0)])
        let state = SortformerState(cache: [1], elapsedMs: 3, turns: file.turns, shortReplies: file.shortReplies)
        let saved = try JSONDecoder().decode(SortformerState.self, from: JSONEncoder().encode(state))
        #expect(saved == state)
        var resumed = SortformerTurns(restored: saved.turns, replies: saved.shortReplies, policy: .shortReplies)
        #expect(resumed.turns == file.turns)
        let later = [DiarizerSegment(start: 2, end: 2.25, speaker: 2), DiarizerSegment(start: 3, end: 4, speaker: 1)]
        for index in 0..<2 {
            let expected = file.add(later, durationMs: 27_190, startMs: 25_190 * Int64(index + 1))
            let actual = resumed.add(later, durationMs: 27_190, startMs: 25_190 * Int64(index + 1))
            #expect(actual == expected)
        }
        #expect(resumed.turns == file.turns)
        #expect(resumed.turns.first == DiarizerTurn(0, 250, 1))
        #expect(SortformerTurns(restored: [], policy: .standard).shortReplies == nil)
    }

    @Test func liveWindowsUseTheOriginalCutoffAndCanResume() {
        let model = URL(fileURLWithPath: "/unused")
        #expect(SortformerConfig(model: model).minDurationOn == 0.3)
        #expect(SortformerConfig(model: model, turnPolicy: .shortReplies).minDurationOn == 0.15)
        let saved = [DiarizerTurn(0, 250, 0)]
        var live = SortformerTurns(restored: saved, policy: .standard)
        _ = live.add([DiarizerSegment(start: 2, end: 3, speaker: 2)], durationMs: 28_000, startMs: 26_000)
        #expect(live.turns == saved + [DiarizerTurn(28_000, 29_000, 2)])
        let checkpoint = SortformerState(cache: [], elapsedMs: 0, turns: saved)
        #expect(throws: SherpaError.restoreFailed) {
            try SortformerStream(model: model, restored: checkpoint, turnPolicy: .shortReplies)
        }
        let ofAFile = SortformerState(cache: [], elapsedMs: 0, turns: saved,
                                      shortReplies: .init(standard: saved, includingReplies: saved))
        #expect(throws: SherpaError.restoreFailed) { try SortformerStream(model: model, restored: ofAFile) }
    }
}
