import Testing
import ZirmetoNotebook

@Suite struct DraftFollowTests {
    // ports: ScreenBehaviourTest#newDraftTextKeepsTheProgressCardInView (the rule that scrolls the draft)
    @Test func aScrollAboveTheEndStopsFollowingAndBackAtTheEndStartsIt() {
        var follow = DraftFollow()
        #expect(follow.sticks, "new text follows from the start")
        follow.scrollEnded(atEnd: false)
        #expect(!follow.sticks)
        follow.scrollEnded(atEnd: true)
        #expect(follow.sticks)
    }

    @Test func newTextDuringAScrollByTheUserDoesNotScroll() {
        var follow = DraftFollow()
        #expect(follow.followsNewText)
        follow.scrollBegan()
        #expect(!follow.followsNewText, "a drag or its deceleration is not interrupted")
        follow.scrollEnded(atEnd: false)
        #expect(!follow.followsNewText)
        follow.scrollBegan()
        follow.scrollEnded(atEnd: true)
        #expect(follow.followsNewText)
    }

    // ports: ScreenBehaviourTest#newDraftTextKeepsTheProgressCardInViewOnA16By9Phone (the 160 dp draft space)
    @Test func theCardStaysFixedWhileTheDraftKeeps160Points() {
        #expect(DraftFollow.pinsCard(area: 0, card: 400), "fixed before the first measurement")
        #expect(DraftFollow.pinsCard(area: 700, card: 540))
        #expect(!DraftFollow.pinsCard(area: 700, card: 541), "a large font scale scrolls card and draft together")
    }

    @Test func theEndCountsWithinAFewPoints() {
        #expect(DraftFollow.isAtEnd(offset: 1_000, visibleHeight: 500, contentHeight: 1_500))
        #expect(DraftFollow.isAtEnd(offset: 995, visibleHeight: 500, contentHeight: 1_500))
        #expect(!DraftFollow.isAtEnd(offset: 900, visibleHeight: 500, contentHeight: 1_500))
        #expect(DraftFollow.isAtEnd(offset: 0, visibleHeight: 500, contentHeight: 200), "content that fits is at its end")
    }

    @Test func followLivePillShowsWhenScrolledUpAndHidesOnResume() {
        var follow = DraftFollow()
        #expect(!follow.showsFollowLive)
        follow.scrollBegan()
        #expect(!follow.showsFollowLive, "hidden while actively dragging")
        follow.scrollEnded(atEnd: false)
        #expect(follow.showsFollowLive)
        follow.resume()
        #expect(follow.followsNewText && !follow.showsFollowLive)
        follow.pause()
        #expect(!follow.followsNewText && follow.showsFollowLive)
    }

    @Test func scrollAnchorCapturesTopVisibleTurnAndResolvesAcrossReplacementTranscripts() {
        typealias F = TranscriptFixtures
        let draftWords = [
            DraftWord(speaker: "s1", startMs: 0, endMs: 2_000, text: "First"),
            DraftWord(speaker: "s2", startMs: 10_000, endMs: 12_000, text: "Second"),
            DraftWord(speaker: "s1", startMs: 20_000, endMs: 22_000, text: "Third"),
        ]
        let draftTranscript = NoteTranscripts.draft(draftWords, tentativeFromMs: nil, labels: [:], automatic: [], suggestions: [])
        let frames: [String: (minY: Double, maxY: Double)] = [
            draftTranscript.turns[0].id: (minY: -120, maxY: -10),
            draftTranscript.turns[1].id: (minY: 12, maxY: 140),
            draftTranscript.turns[2].id: (minY: 160, maxY: 280),
        ]
        let anchor = TranscriptScrollAnchor.visibleAnchor(in: draftTranscript, frames: frames, topInset: 0, viewportHeight: 300)
        #expect(anchor == TranscriptScrollAnchor(turnID: draftTranscript.turns[1].id, time: 10))

        // Replacement sealed transcript with shifted word indices (different turn IDs) still resolves by timestamp.
        let sealedNote = F.note([
            F.W("a", 0, 1_000, "Intro"),
            F.W("a", 1_100, 2_000, "First"),
            F.W("b", 10_000, 12_000, "Second"),
            F.W("a", 20_000, 22_000, "Third"),
        ], speakers: [NoteSpeaker(id: "a", name: "Alex"), NoteSpeaker(id: "b", name: "Sam")])
        let sealedTranscript = NoteTranscripts.sealed(sealedNote, voices: [], suggestions: [])
        #expect(anchor?.targetTurnID(in: sealedTranscript) == sealedTranscript.turns[1].id)
    }
}
