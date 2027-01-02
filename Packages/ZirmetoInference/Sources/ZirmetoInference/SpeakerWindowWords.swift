import ZirmetoCore

/// Words for whole-file speaker analysis, in document order. Times may go backwards. Keep the time bounds of
/// each half so a speaker window can skip unrelated passages without sorting the transcript or copying its words.
struct SpeakerWindowWords {
    private enum Contents {
        case words(ArraySlice<Word>)
        indirect case halves(SpeakerWindowWords, SpeakerWindowWords)
    }

    private let earliestStart: Int64
    private let latestEnd: Int64
    private let contents: Contents

    init(_ words: [Word]) { self.init(words[...]) }

    private init(_ words: ArraySlice<Word>) {
        // About one speaker window of ordinary speech. Both halves always get smaller.
        if words.count <= 64 {
            var start = Int64.max, end = Int64.min
            for word in words {
                start = min(start, word.startMs)
                end = max(end, word.endMs)
            }
            earliestStart = start
            latestEnd = end
            contents = .words(words)
        } else {
            let middle = words.count / 2
            let left = Self(words.prefix(middle)), right = Self(words.dropFirst(middle))
            earliestStart = min(left.earliestStart, right.earliestStart)
            latestEnd = max(left.latestEnd, right.latestEnd)
            contents = .halves(left, right)
        }
    }

    /// Keep the words on the window's clock, with no speaker or confidence inherited from an earlier analysis.
    func overlapping(startMs: Int64, endMs: Int64) -> [Word] {
        var inside: [Word] = []
        collect(startMs, endMs, into: &inside)
        return inside
    }

    private func collect(_ startMs: Int64, _ endMs: Int64, into inside: inout [Word]) {
        guard latestEnd > startMs && earliestStart < endMs else { return }
        switch contents {
        case .words(let words):
            for word in words where word.endMs > startMs && word.startMs < endMs {
                inside.append(Word("", max(word.startMs, startMs) - startMs,
                                   min(word.endMs, endMs) - startMs, word.text))
            }
        case .halves(let left, let right):
            left.collect(startMs, endMs, into: &inside)
            right.collect(startMs, endMs, into: &inside)
        }
    }
}
