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
    }
}
