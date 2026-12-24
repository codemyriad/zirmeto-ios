import Foundation
import Testing
@testable import ZirmetoNotebook

@Suite struct BookmarkPreviewTests {
    typealias F = TranscriptFixtures

    @Test func emptyTranscriptReturnsNil() {
        #expect(NoteTranscript.empty.bookmarkPreview(at: 5.0) == nil)
    }

    @Test func findsSpeakerAndWordsAtTime() {
        let note = F.note([
            F.W("a", 1_000, 1_300, "Good"),
            F.W("a", 1_400, 1_800, "morning"),
            F.W("a", 1_900, 2_300, "everyone"),
            F.W("a", 2_400, 2_600, "let"),
            F.W("a", 2_700, 2_900, "us"),
            F.W("a", 3_000, 3_400, "start"),
            F.W("b", 5_000, 5_400, "Sounds"),
            F.W("b", 5_500, 5_800, "good"),
            F.W("b", 5_900, 6_000, "to"),
            F.W("b", 6_100, 6_400, "me"),
        ], speakers: [
            NoteSpeaker(id: "a", name: "Alex"),
            NoteSpeaker(id: "b", name: "Sam"),
        ])
        let transcript = NoteTranscripts.sealed(note, voices: [], suggestions: [])

        let atFirst = transcript.bookmarkPreview(at: 1.5)
        #expect(atFirst?.speaker == .named("Alex"))
        #expect(atFirst?.words == "morning everyone let us start")

        let atSecond = transcript.bookmarkPreview(at: 5.6)
        #expect(atSecond?.speaker == .named("Sam"))
        #expect(atSecond?.words == "good to me")

        let beforeFirst = transcript.bookmarkPreview(at: 0.2)
        #expect(beforeFirst?.speaker == .named("Alex"))
        #expect(beforeFirst?.words.hasPrefix("Good morning") == true)
    }

    @Test func longTranscriptLookupScalesNearLinearly() throws {
        let count = 20_000
        let words = (0..<count).map { i in
            F.W("a", i * 500, i * 500 + 400, "word\(i)")
        }
        let note = F.note(words, speakers: [NoteSpeaker(id: "a", name: "Alex")])
        let transcript = NoteTranscripts.sealed(note, voices: [], suggestions: [])
        let (_, elapsed) = try measureThreadCPU {
            for probe in stride(from: 0, to: count, by: 20) {
                let preview = transcript.bookmarkPreview(at: Double(probe) * 0.5 + 0.1)
                #expect(preview?.speaker == .named("Alex"))
                #expect(preview?.words.hasPrefix("word\(probe)") == true)
            }
        }
        #expect(elapsed < .seconds(1), "1000 bookmark previews over 20k words should be well under 1 s CPU time")
    }

    @Test func turnIDCoveringDistinguishesCoveredAndUncoveredMoments() {
        #expect(NoteTranscript.empty.turnID(covering: 0) == nil)
        let note = F.note([
            F.W("a", 1_000, 1_500, "First"),
            F.W("a", 1_600, 2_200, "turn"),
            F.W("b", 5_000, 5_500, "Second"),
            F.W("b", 5_600, 6_400, "turn"),
        ], speakers: [
            NoteSpeaker(id: "a", name: "Alex"),
            NoteSpeaker(id: "b", name: "Sam"),
        ])
        let transcript = NoteTranscripts.sealed(note, voices: [], suggestions: [])
        #expect(transcript.turns.count == 2)
        let firstID = transcript.turns[0].id
        let secondID = transcript.turns[1].id

        #expect(transcript.turnID(covering: 0.2) == nil, "before first word is uncovered")
        #expect(transcript.turnID(covering: 1.0) == firstID, "inclusive start of first turn is covered")
        #expect(transcript.turnID(covering: 1.5) == firstID)
        #expect(transcript.turnID(covering: 2.2) == nil, "exclusive end of first turn is uncovered")
        #expect(transcript.turnID(covering: 3.5) == nil, "silence gap between turns is uncovered")
        #expect(transcript.turnID(covering: 5.0) == secondID, "inclusive start of second turn is covered")
        #expect(transcript.turnID(covering: 5.2) == secondID)
        #expect(transcript.turnID(covering: 6.4) == nil, "exclusive end of last turn is uncovered")
        #expect(transcript.turnID(covering: 6.5) == nil, "timestamp beyond transcribed words is uncovered")
        #expect(transcript.turnID(covering: 120.0) == nil)
    }

    @Test func turnIDCoveringHandlesOverlappingTurnsAndGaps() {
        let words = [
            DraftWord(speaker: "a", startMs: 1_000, endMs: 2_000, text: "Outer"),
            DraftWord(speaker: "a", startMs: 5_000, endMs: 6_000, text: "continues"),
            DraftWord(speaker: "b", startMs: 2_500, endMs: 4_000, text: "Inner"),
            DraftWord(speaker: "c", startMs: 9_000, endMs: 10_000, text: "Later"),
        ]
        let transcript = NoteTranscripts.draft(words, tentativeFromMs: nil, labels: [:], automatic: [], suggestions: [])
        let outerID = transcript.turns.first { $0.speakerID == "a" }?.id
        let innerID = transcript.turns.first { $0.speakerID == "b" }?.id
        let laterID = transcript.turns.first { $0.speakerID == "c" }?.id
        #expect(outerID != nil && innerID != nil && laterID != nil)

        #expect(transcript.turnID(covering: 0.9) == nil)
        #expect(transcript.turnID(covering: 1.5) == outerID)
        #expect(transcript.turnID(covering: 3.0) == innerID, "overlapping inner turn covers its interval")
        #expect(transcript.turnID(covering: 4.5) == outerID, "after inner turn ends, outer turn still covers timestamp")
        #expect(transcript.turnID(covering: 6.0) == nil, "exclusive end of outer turn is uncovered")
        #expect(transcript.turnID(covering: 7.5) == nil, "gap before later turn is uncovered")
        #expect(transcript.turnID(covering: 9.5) == laterID)
    }
}
