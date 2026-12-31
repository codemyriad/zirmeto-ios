import ZirmetoCore
import Foundation

/// Whether a transcript still fits the word body of a Zirmeto document (`WordBodyBudget`), counted the way an export
/// writes it: one item per word, each with a speaker id as long as the ones the speaker step gives.
public enum TranscriptBudget {
    /// As long as a speaker id after analysis: a UUID prefix, `_` and the analyzer's own id.
    static let speakerID = String(repeating: "0", count: 40)

    /// The most body bytes one transcript may have.
    public static let maxBytes = WordBodyBudget.maxBytes

    /// Counts the final words that a checkpoint holds. Each item in WordBodyBudget includes its own
    /// comma, so a new batch adds just the bytes above the empty body. The language is counted once.
    package struct Count: Sendable {
        package private(set) var bytes: Int64

        package init(_ words: [DraftWord], language: String) {
            bytes = Self.size(words, language: language)
        }

        package mutating func append(_ words: [DraftWord]) {
            guard !words.isEmpty else { return }
            bytes += Self.size(words, language: "") - WordBodyBudget.bytes([])
        }

        private static func size(_ words: [DraftWord], language: String) -> Int64 {
            let items = words.map { Word(speakerID, $0.startMs, $0.endMs, $0.text) }
            return WordBodyBudget.bytes(items, language: language)
        }
    }

    public static func bytes(_ segments: [TranscriptSegment], language: String = "") -> Int64 {
        Count(segments.flatMap(\.draftWords), language: language).bytes
    }

    public static func fits(_ segments: [TranscriptSegment], language: String = "",
                            maxBytes: Int64 = TranscriptBudget.maxBytes) -> Bool {
        bytes(segments, language: language) <= maxBytes
    }
}
