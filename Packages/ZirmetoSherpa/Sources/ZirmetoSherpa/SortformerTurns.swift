import ZirmetoNotebook

/// A full-file pass gets shorter turns from the same model invocation. A brief sound
/// alone must never create a new speaker or change whose voice we save.
struct SortformerTurns {
    private var standard: TurnHistory
    private var includingReplies: TurnHistory?

    /// `replies` is the saved state of a pass with the `shortReplies` policy.
    init(restored: [DiarizerTurn], replies: DiarizerState.ShortReplies? = nil, policy: Diarization.TurnPolicy) {
        standard = TurnHistory(replies?.standard ?? restored)
        if policy == .shortReplies { includingReplies = TurnHistory(replies?.includingReplies ?? []) }
    }

    /// What a saved state keeps for the `shortReplies` policy; nil for the standard one.
    var shortReplies: DiarizerState.ShortReplies? {
        includingReplies.map { .init(standard: standard.turns, includingReplies: $0.turns) }
    }

    /// Judge the original segment in seconds, just as the native filter does. Trimming
    /// the overlap afterwards can turn a long utterance into a few milliseconds.
    /// Always return the usual turns for clip selection and live transcription.
    mutating func add(_ segments: [DiarizerSegment], durationMs: Int64, startMs: Int64) -> [DiarizerTurn] {
        let turns = Diarization.chunkTurns(segments, durationMs: durationMs)
        let regular: [DiarizerTurn]
        if includingReplies != nil {
            includingReplies?.add(turns, startMs: startMs)
            let longer = segments.filter { $0.end - $0.start > Diarization.minDurationOn }
            regular = Diarization.chunkTurns(longer, durationMs: durationMs)
        } else {
            regular = turns
        }
        standard.add(regular, startMs: startMs)
        return regular
    }

    /// A later turn can confirm an earlier reply. Require the ordinary turn to
    /// survive the overlap cut so the same speaker slots appear in either mode.
    var turns: [DiarizerTurn] {
        guard let includingReplies else { return standard.turns }
        let confirmed = Set(standard.turns.map(\.speaker))
        return includingReplies.turns.filter { confirmed.contains($0.speaker) }
    }
}
