import Foundation
import Testing
import ZirmetoCore
@testable import ZirmetoNotebook

@Suite struct TranscriptBudgetTests {
    /// Compare to the complete draft and the original forty-byte speaker allowance at every boundary.
    @Test func appendingSegmentsCountsTheSameBytesAsTheFullBody() {
        let terms = ["warm", " two\t", "a\"b", "\\", "\u{0}\u{1f}", "😺", "北", "e\u{301}", "à", " \n", ""]
        let segments: [TranscriptSegment] = (0..<48).map { i in
            let start = Double(i) * 1.125
            let text = terms[i % terms.count]
            let words = [
                TimedWord(text: text, start: start, end: start + 0.6755, lowConfidenceSpeaker: true),
                TimedWord(text: " \(text)\n", start: start + 0.68, end: start + 1)
            ]
            return TranscriptSegment(text: " \(text) ", start: start, end: start + 1,
                                     speakerID: i.isMultiple(of: 3) ? nil : "a/b", words: i.isMultiple(of: 5) ? [] : words)
        }
        let speaker = String(repeating: "0", count: 40)
        for language in ["", "und", "it-IT", "日本語", "\\\"\n"] {
            var count = TranscriptBudget.Count([], language: language)
            #expect(count.bytes == WordBodyBudget.bytes([], language: language))
            var prior: [TranscriptSegment] = []
            for segment in segments {
                let restored = TranscriptBudget.Count(prior.flatMap(\.draftWords), language: language)
                #expect(restored.bytes == count.bytes)
                let before = count.bytes
                count.append([])
                #expect(count.bytes == before)
                count.append(segment.draftWords)
                prior.append(segment)
                let all = prior.flatMap(\.draftWords).map { Word(speaker, $0.startMs, $0.endMs, $0.text) }
                let expected = WordBodyBudget.bytes(all, language: language)
                #expect(count.bytes == expected)
                #expect(TranscriptBudget.fits(prior, language: language, maxBytes: expected))
                #expect(!TranscriptBudget.fits(prior, language: language, maxBytes: expected - 1))
            }
        }
    }
}
