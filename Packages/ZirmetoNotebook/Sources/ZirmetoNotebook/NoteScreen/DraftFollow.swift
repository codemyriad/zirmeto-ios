/// Auto-follow of the running job's draft (Android `DraftList`): new text scrolls the end of the draft into view while
/// it sticks to the end and no scroll by the user is under way. A scroll that ends above the end stops it, and a scroll
/// back to the end starts it again.
/// Opening the screen does not scroll. The progress card stays fixed above the draft while at least `minDraftSpace`
/// is left for the draft below it (about six draft lines); otherwise card and draft scroll together.
public struct DraftFollow: Hashable, Sendable {
    /// The space the draft keeps below a fixed card, in points (Android's 160 dp).
    public static let minDraftSpace: Double = 160

    /// New text scrolls to the end.
    public private(set) var sticks = true

    /// A scroll by the user is under way (dragging or decelerating): new text leaves it alone.
    public private(set) var userScrolling = false

    public init(sticks: Bool = true) { self.sticks = sticks }

    /// Whether new text scrolls to the end now.
    public var followsNewText: Bool { sticks && !userScrolling }

    /// Whether the floating "Follow live" pill should be shown (scrolled away from the end and not mid-drag).
    public var showsFollowLive: Bool { !sticks && !userScrolling }

    /// A scroll by the user started.
    public mutating func scrollBegan() { userScrolling = true }

    /// A scroll by the user ended, at the end of the draft or above it.
    public mutating func scrollEnded(atEnd: Bool) {
        sticks = atEnd
        userScrolling = false
    }

    /// The user tapped "Follow live": resume sticking to the end.
    public mutating func resume() {
        sticks = true
        userScrolling = false
    }

    /// Pause auto-follow (for example when revealing an earlier in-note search match).
    public mutating func pause() {
        sticks = false
        userScrolling = false
    }

    /// Whether the card stays fixed above the draft, in an `area` that tall with a card `card` tall (margins included).
    /// Before the first measurement (`area` 0) it is fixed.
    public static func pinsCard(area: Double, card: Double) -> Bool {
        area <= 0 || area - card >= minDraftSpace
    }

    /// Whether a scroll view whose content is `contentHeight` tall shows its end at `offset`, `visibleHeight` of it in
    /// view; content that fits is at its end.
    public static func isAtEnd(offset: Double, visibleHeight: Double, contentHeight: Double) -> Bool {
        offset + visibleHeight >= contentHeight - endTolerance
    }

    /// Points from the end that still count as the end: a fling rarely stops on the last point.
    static let endTolerance: Double = 8
}

/// Captures and resolves a reader's scrolled-away position across transcript handoffs
/// (Recording -> Transcribing -> Completed) so the same passage stays visible even when
/// turn IDs or surrounding chrome change.
public struct TranscriptScrollAnchor: Equatable, Sendable {
    public let turnID: String
    public let time: Double

    public init(turnID: String, time: Double) {
        self.turnID = turnID
        self.time = time
    }

    /// The turn closest to the vertical center of the visible viewport below `topInset`, or nil if none.
    /// Iterates only the laid-out `frames` and resolves each turn via `transcript.position(of:)` in O(|frames|).
    public static func visibleAnchor(
        in transcript: NoteTranscript,
        frames: [String: (minY: Double, maxY: Double)],
        topInset: Double,
        viewportHeight: Double
    ) -> TranscriptScrollAnchor? {
        guard viewportHeight > 0 else { return nil }
        let centerY = viewportHeight * 0.5
        var best: (position: Int, turn: NoteTurn, distance: Double)?
        for (turnID, frame) in frames {
            let visibleTop = frame.minY - topInset
            let visibleBottom = frame.maxY - topInset
            guard visibleBottom > 0, visibleTop < viewportHeight else { continue }
            guard let position = transcript.position(of: turnID) else { continue }
            let turn = transcript.turns[position]
            let midY = (visibleTop + visibleBottom) * 0.5
            let distance = abs(midY - centerY)
            if let current = best {
                if distance < current.distance || (distance == current.distance && position < current.position) {
                    best = (position, turn, distance)
                }
            } else {
                best = (position, turn, distance)
            }
        }
        guard let turn = best?.turn else { return nil }
        return TranscriptScrollAnchor(turnID: turn.id, time: turn.start)
    }

    /// The end of `transcript`, up to 5 s early: a replacement's last words need not end at the same millisecond.
    static func end(of transcript: NoteTranscript) -> TranscriptScrollAnchor? {
        guard let last = transcript.turns.last else { return nil }
        return TranscriptScrollAnchor(turnID: last.id, time: max(last.start, (last.words.last?.end ?? last.start) - 5))
    }

    /// Whether a replacement `transcript` has progressed far enough to cover this held passage.
    public func isCovered(by transcript: NoteTranscript) -> Bool {
        guard !transcript.isEmpty else { return false }
        if let exact = transcript.turn(turnID), abs(exact.start - time) <= 5 {
            return true
        }
        return transcript.turnID(covering: time) != nil || transcript.reaches(time)
    }

    /// Whether the view should retain `retained` instead of switching to `replacement` yet.
    /// Retains while a replacement transcript is still empty during a live handoff, and while a growing
    /// draft has not yet covered the reader's held `anchor` passage (or while the user is actively scrolling
    /// or searching within the retained transcript).
    public static func shouldRetainPrevious(
        retained: NoteTranscript,
        replacement: NoteTranscript,
        mode: NoteMode,
        anchor: TranscriptScrollAnchor?,
        isQueuedOrFinishing: Bool,
        hasSealedTranscript: Bool,
        userScrolling: Bool = false,
        searchActive: Bool = false
    ) -> Bool {
        guard !retained.isEmpty else { return false }
        if replacement.isEmpty {
            return (mode == .audioOnly && isQueuedOrFinishing)
                || mode.showsDraft
                || (mode.showsReading && hasSealedTranscript)
        }
        if mode.showsDraft, let anchor, userScrolling || searchActive || !anchor.isCovered(by: replacement) {
            return true
        }
        return false
    }

    /// Resolves the anchor in a replacement `transcript`: prefers the exact `turnID` if present and close in time,
    /// otherwise falls back to the turn covering `time` or the nearest turn by start time.
    public func targetTurnID(in transcript: NoteTranscript) -> String? {
        guard !transcript.isEmpty else { return nil }
        if let exact = transcript.turn(turnID), abs(exact.start - time) <= 5 {
            return exact.id
        }
        if let covering = transcript.turnID(covering: time) {
            return covering
        }
        return transcript.turns.min(by: { abs($0.start - time) < abs($1.start - time) })?.id
    }
}

/// Tracks a reader's held passage across transcript handoffs (Recording -> Transcribing -> Completed),
/// separating transcript retention (keeping the previous transcript while a replacement draft has not yet
/// covered the reader's current passage) from pending scroll restoration (re-centering once the
/// replacement transcript mounts).
public struct TranscriptHandoff: Equatable, Sendable {
    /// The passage currently held in the retained transcript. While a growing replacement draft has not
    /// yet covered this passage, the previous transcript stays on screen.
    public private(set) var retentionAnchor: TranscriptScrollAnchor?

    /// The passage to restore once the replacement transcript takes over. Cleared on explicit navigation
    /// after takeover so a late restoration task never overrides the user's newer position.
    public private(set) var pendingRestoration: TranscriptScrollAnchor?

    /// Where the transcript of a reader who follows its end stopped when a job began to replace it. Until the job's
    /// draft reaches it, the longer transcript stays on screen. Following goes on, so nothing is restored.
    public private(set) var followedEnd: TranscriptScrollAnchor?

    public init(retentionAnchor: TranscriptScrollAnchor? = nil, pendingRestoration: TranscriptScrollAnchor? = nil) {
        self.retentionAnchor = retentionAnchor
        self.pendingRestoration = pendingRestoration
    }

    /// Begin a handoff from `anchor` (e.g. leaving Recording or Transcribing while scrolled away).
    public mutating func begin(at anchor: TranscriptScrollAnchor) {
        retentionAnchor = anchor
        pendingRestoration = anchor
        followedEnd = nil
    }

    /// The mode changed with `shown` on screen. A recording that stopped, or a job that goes on, starts its draft over.
    public mutating func modeChanged(from old: NoteMode, to new: NoteMode, shown: NoteTranscript, following: Bool) {
        if new.showsReading {
            followedEnd = nil
        } else if following, old == .recording || (old.showsDraft && new == .processing) {
            followedEnd = TranscriptScrollAnchor.end(of: shown)
        }
    }

    /// The reader navigated to `anchor` (by scrolling, revealing a bookmark, or navigating search).
    /// - When `retainingPrevious` is true, the reader is moving within the retained transcript: keep
    ///   retaining until the replacement covers the new passage, and aim restoration at the new passage.
    /// - When `retainingPrevious` is false, the replacement is already active: clear any pending
    ///   restoration so it cannot yank the viewport back against the user's newer choice.
    public mutating func navigated(to anchor: TranscriptScrollAnchor?, retainingPrevious: Bool) {
        if retainingPrevious {
            if let anchor {
                retentionAnchor = anchor
                pendingRestoration = anchor
                followedEnd = nil
            }
        } else {
            retentionAnchor = nil
            pendingRestoration = nil
            followedEnd = nil
        }
    }

    /// The user tapped "Follow live": release both retention and pending restoration so the live
    /// replacement transcript takes over immediately and sticks to its end.
    public mutating func followLive() {
        retentionAnchor = nil
        pendingRestoration = nil
        followedEnd = nil
    }

    /// Restoration completed (or could not resolve a target in the replacement transcript).
    public mutating func finishRestoration() {
        retentionAnchor = nil
        pendingRestoration = nil
        followedEnd = nil
    }

    /// Whether the view should retain `retained` instead of switching to `replacement` yet.
    public func shouldRetainPrevious(
        retained: NoteTranscript,
        replacement: NoteTranscript,
        mode: NoteMode,
        isQueuedOrFinishing: Bool,
        hasSealedTranscript: Bool,
        userScrolling: Bool = false,
        searchActive: Bool = false
    ) -> Bool {
        if mode == .processing, let followedEnd, followedEnd.isCovered(by: retained),
           !followedEnd.isCovered(by: replacement) {
            return true
        }
        return TranscriptScrollAnchor.shouldRetainPrevious(
            retained: retained,
            replacement: replacement,
            mode: mode,
            anchor: retentionAnchor,
            isQueuedOrFinishing: isQueuedOrFinishing,
            hasSealedTranscript: hasSealedTranscript,
            userScrolling: userScrolling,
            searchActive: searchActive
        )
    }
}
