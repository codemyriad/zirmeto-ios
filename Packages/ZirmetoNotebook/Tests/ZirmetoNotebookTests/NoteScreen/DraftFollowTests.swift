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
            draftTranscript.turns[1].id: (minY: 80, maxY: 200),
            draftTranscript.turns[2].id: (minY: 220, maxY: 340),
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

    @Test func incrementalDraftRetainsPreviousUntilHeldPassageIsCovered() {
        let liveWords = (0..<24).map { i in
            DraftWord(speaker: i.isMultiple(of: 2) ? "s1" : "s2", startMs: Int64(i * 3_000), endMs: Int64(i * 3_000 + 2_000), text: "Live\(i)")
        }
        let live = NoteTranscripts.draft(liveWords, tentativeFromMs: nil, labels: [:], automatic: [], suggestions: [])
        let held = TranscriptScrollAnchor(turnID: live.turns[11].id, time: live.turns[11].start) // 33s

        // Initially short replacement draft (sentences 0..2, 0..8s) does not cover 33s.
        let shortDraft = NoteTranscripts.draft(Array(liveWords.prefix(3)), tentativeFromMs: nil, labels: [:], automatic: [], suggestions: [])
        #expect(!held.isCovered(by: shortDraft))
        #expect(TranscriptScrollAnchor.shouldRetainPrevious(
            retained: live, replacement: shortDraft, mode: .processing,
            anchor: held, isQueuedOrFinishing: false, hasSealedTranscript: false
        ))

        // Clearing the anchor (e.g. user tapped Follow live or scrolled) releases retention immediately.
        #expect(!TranscriptScrollAnchor.shouldRetainPrevious(
            retained: live, replacement: shortDraft, mode: .processing,
            anchor: nil, isQueuedOrFinishing: false, hasSealedTranscript: false
        ))

        // Once the replacement draft reaches 33s (12 sentences), it covers the held passage and takes over.
        let caughtUpDraft = NoteTranscripts.draft(Array(liveWords.prefix(12)), tentativeFromMs: nil, labels: [:], automatic: [], suggestions: [])
        #expect(held.isCovered(by: caughtUpDraft))
        #expect(!TranscriptScrollAnchor.shouldRetainPrevious(
            retained: live, replacement: caughtUpDraft, mode: .processing,
            anchor: held, isQueuedOrFinishing: false, hasSealedTranscript: false
        ))
    }

    @Test func visibleAnchorScalesWithVisibleFramesRatherThanTotalTurns() throws {
        func makeTranscript(turnCount: Int) -> NoteTranscript {
            let words = (0..<turnCount).map { i in
                DraftWord(speaker: i.isMultiple(of: 2) ? "s1" : "s2", startMs: Int64(i * 2_000), endMs: Int64(i * 2_000 + 1_500), text: "t\(i)")
            }
            return NoteTranscripts.draft(words, tentativeFromMs: nil, labels: [:], automatic: [], suggestions: [])
        }
        let small = makeTranscript(turnCount: 500)
        let large = makeTranscript(turnCount: 10_000)

        func visibleFrames(in transcript: NoteTranscript, startIndex: Int) -> [String: (minY: Double, maxY: Double)] {
            var frames: [String: (minY: Double, maxY: Double)] = [:]
            for offset in 0..<8 {
                let turn = transcript.turns[startIndex + offset]
                let y = Double(offset) * 80 - 40
                frames[turn.id] = (minY: y, maxY: y + 70)
            }
            return frames
        }

        let smallFrames = visibleFrames(in: small, startIndex: 250)
        let largeFrames = visibleFrames(in: large, startIndex: 5_000)
        let iterations = 5_000

        let (smallAnchor, smallCPU) = try measureThreadCPU {
            var last: TranscriptScrollAnchor?
            for _ in 0..<iterations {
                last = TranscriptScrollAnchor.visibleAnchor(in: small, frames: smallFrames, topInset: 0, viewportHeight: 500)
            }
            return last
        }
        let (largeAnchor, largeCPU) = try measureThreadCPU {
            var last: TranscriptScrollAnchor?
            for _ in 0..<iterations {
                last = TranscriptScrollAnchor.visibleAnchor(in: large, frames: largeFrames, topInset: 0, viewportHeight: 500)
            }
            return last
        }

        #expect(smallAnchor?.turnID == small.turns[253].id)
        #expect(largeAnchor?.turnID == large.turns[5_003].id)
        // 20x more total turns with the same 8 visible frames must stay bounded (O(visible frames), not O(total turns)).
        #expect(largeCPU < .milliseconds(500), "5000 scroll frames over 10k turns with 8 visible frames must stay well under 500 ms CPU")
        let floor = max(smallCPU, .milliseconds(5))
        #expect(largeCPU < floor * 6, "20x total turns with fixed visible frames must not scale linearly with total turns")
    }
}
