import SwiftUI
import ZirmetoEngine
import ZirmetoNotebook

/// Unified scroll view for the Meeting screen across Recording, Transcribing, Paused, Queued, Failed, Audio-only,
/// Completed, and Unplayable modes. Sharing one `ScrollView` and `ScrollPosition` across every state keeps scroll
/// position, `DraftFollow`, `BookmarksSection`, and in-meeting search continuous across Recording -> Transcribing ->
/// Completed transitions.
struct NoteReadingScroll: View {
    let note: Note
    let mode: NoteMode
    let transcript: NoteTranscript
    let activeTranscript: NoteTranscript
    let retainsPrevious: Bool
    let subtitle: NoteSubtitle?
    let matches: [TranscriptMatch]
    let current: Int
    let model: NoteScreenModel
    let cache: TranscriptCache
    let actions: TranscriptActions
    let suggestion: (NoteTurn) -> AnyView?
    let openDetails: () -> Void
    @Binding var draftFollow: DraftFollow
    @Binding var handoff: TranscriptHandoff
    let followLiveTrigger: Int
    var headerTitleVisible = true
    var titleVisibilityChanged: ((Bool) -> Void)? = nil
    @Environment(PlaybackStore.self) private var playback
    @Environment(ProcessingStore.self) private var processing
    @Environment(RecordingStore.self) private var recording
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var geometry = FollowGeometry()
    @State private var scrollPosition = ScrollPosition()
    @State private var areaHeight: CGFloat = 0
    @State private var headerHeight: CGFloat = 0
    @State private var stripHeight: CGFloat = 0
    @State private var contentScrolled = false
    @State private var completedScrolls = 0
    @State private var userScrollInFlight = false
    @State private var lastTranscriptSource: TranscriptSource = .none
    @State private var lastRevealedMatchTurnID: String?
    @Environment(\.uiTesting) private var uiTesting

    private enum TranscriptSource: Equatable {
        case none, recording, draft, reading
    }

    private var currentTranscriptSource: TranscriptSource {
        if mode == .recording {
            return activeTranscript.isEmpty ? .none : .recording
        } else if mode.showsDraft {
            if let draft = model.shownDraft, !draft.words.isEmpty, !cache.draft(draft).isEmpty {
                return .draft
            }
            return .none
        } else if mode.showsReading {
            return transcript.isEmpty ? .none : .reading
        }
        return .none
    }

    private var handoffRestoreKey: String? {
        guard let anchor = handoff.pendingRestoration,
              currentTranscriptSource == .draft || currentTranscriptSource == .reading,
              currentTranscriptSource != lastTranscriptSource,
              !retainsPrevious,
              !activeTranscript.isEmpty else { return nil }
        if currentTranscriptSource == .draft, !anchor.isCovered(by: activeTranscript) {
            return nil
        }
        return "\(currentTranscriptSource)-\(anchor.turnID)"
    }

    private func updateHandoffForNavigation(to anchor: TranscriptScrollAnchor?) {
        let hadPending = handoff.pendingRestoration != nil
        handoff.navigated(to: anchor, retainingPrevious: retainsPrevious)
        if hadPending, handoff.pendingRestoration == nil, currentTranscriptSource != .none {
            lastTranscriptSource = currentTranscriptSource
        }
    }

    private func anchor(for turnID: String) -> TranscriptScrollAnchor? {
        activeTranscript.turn(turnID).map { TranscriptScrollAnchor(turnID: $0.id, time: $0.start) }
    }

    /// About one line of the transcript's body text.
    private static let lineHeight: CGFloat = 24
    private static let liveEndID = "meetingLiveTranscriptEnd"

    private var currentMatch: TranscriptMatch? { matches.indices.contains(current) ? matches[current] : nil }

    /// Pin the header and live status strip above the scrolling transcript during Recording and Transcribing when the
    /// viewport leaves at least `DraftFollow.minDraftSpace` below them; otherwise scroll the header with the content.
    /// During Recording, the compact status strip (status + live timer) stays independently pinned regardless of size.
    private var pinsLiveHeader: Bool {
        let combined = headerHeight + stripHeight + Spacing.row + Spacing.gutter + Spacing.tight
        return mode.isLive && DraftFollow.pinsCard(area: areaHeight, card: combined)
    }

    private var pinsTopArea: Bool {
        pinsLiveHeader || mode == .recording
    }

    /// Whether live auto-follow and retained-handoff scroll tracking apply in the current mode
    /// (Recording, Transcribing/Paused draft, or an intermediate mode retaining the previous live transcript,
    /// such as `.audioOnly` during post-recording compression).
    private var tracksLiveScroll: Bool {
        mode.isLive || mode.showsDraft || (retainsPrevious && !mode.showsReading)
    }

    /// Live speaker renaming stays in Transcribing (while naming is open) and Completed; during active Recording
    /// live speaker labels are read-only (D-1690).
    private var speakersRenamable: Bool {
        switch mode {
        case .recording: false
        case .reading: true
        default: mode.showsReading || (model.shownDraft?.namingOpen ?? false)
        }
    }

    var body: some View {
        @Bindable var model = model
        let pinned = pinsLiveHeader
        let topPinned = pinsTopArea
        let hits = TranscriptHits(matches, current: current)
        VStack(spacing: 0) {
            if topPinned {
                pinnedHeaderAndStrip(includesHeader: pinned)
                    .padding(.horizontal, Spacing.gutter)
                    .padding(.top, 8)
                    .padding(.bottom, Spacing.tight)
                    .meetingReadableWidth()
                if contentScrolled {
                    Rectangle().fill(Color.line).frame(height: 1)
                        .accessibilityIdentifier("transcribingScrolledDivider")
                        .accessibilityHidden(true)
                }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: Spacing.section) {
                        if !pinned {
                            headerView(tracksCollapse: !mode.isLive)
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
                        }
                        let bodySections = pinned ? mode.sections.filter { $0 != .card } : mode.sections
                        ForEach(bodySections, id: \.self) { section in
                            NoteSectionView(section: section, note: note, mode: mode, model: model,
                                            openDetails: openDetails)
                        }
                        if !note.bookmarks.isEmpty {
                            BookmarksSection(note: note, transcript: activeTranscript,
                                             isExpanded: $model.showBookmarks, model: model,
                                             canSeek: mode.hasPlayer,
                                             revealTurn: { turnID in
                                                 let targetAnchor = anchor(for: turnID)
                                                 if let targetAnchor { geometry.visibleAnchor = targetAnchor }
                                                 updateHandoffForNavigation(to: targetAnchor)
                                                 if tracksLiveScroll { draftFollow.pause() }
                                                 withAnimation(reduceMotion ? nil : .default) {
                                                     proxy.scrollTo(turnID, anchor: .center)
                                                 }
                                             })
                        }
                        let summaryState = processing.summaries?.state(for: note.id) ?? .idle
                        let summaryAvailable = processing.summaryModels != nil
                        let isDownloadingSummaryModel = processing.summaryModels?.isDownloading == true
                        let showSummaryAtTop = mode == .reading && !transcript.isEmpty
                            && (note.currentSummary != nil || summaryState != .idle || isDownloadingSummaryModel)
                        if showSummaryAtTop, let summaries = processing.summaries {
                            MeetingSummarySection(
                                note: note,
                                state: summaryState,
                                isDownloadingModel: isDownloadingSummaryModel,
                                summarize: { summaries.summarize(noteID: note.id) },
                                cancel: { summaries.cancel(noteID: note.id) }
                            )
                        }
                        if mode == .recording {
                            if !activeTranscript.isEmpty {
                                RecordingLiveTranscriptSection(transcript: activeTranscript, hits: hits, geometry: geometry)
                            }
                        } else if mode.showsDraft {
                            if !retainsPrevious, let draft = model.shownDraft, !draft.words.isEmpty {
                                RunningDraft(model: model, cache: cache, fallbackTranscript: activeTranscript,
                                             hits: hits, geometry: geometry)
                            } else if !activeTranscript.isEmpty {
                                RecordingLiveTranscriptSection(transcript: activeTranscript, hits: hits, geometry: geometry)
                            }
                        } else if note.saysNoSpeech(in: mode) {
                            NoSpeechState()
                        } else if !transcript.isEmpty {
                            ReadingTranscript(noteID: note.id, transcript: transcript, hits: hits,
                                              renamable: true, following: model.screen.follow.following,
                                              actions: actions, geometry: geometry, proxy: proxy,
                                              position: $scrollPosition, suggestion: suggestion)
                            if mode == .reading, !showSummaryAtTop, summaryAvailable, let summaries = processing.summaries {
                                MeetingSummarySection(
                                    note: note,
                                    state: summaryState,
                                    isDownloadingModel: isDownloadingSummaryModel,
                                    summarize: { summaries.summarize(noteID: note.id) },
                                    cancel: { summaries.cancel(noteID: note.id) }
                                )
                            }
                        } else if !activeTranscript.isEmpty {
                            RecordingLiveTranscriptSection(transcript: activeTranscript, hits: hits, geometry: geometry)
                        }
                    }
                    .padding(.horizontal, Spacing.gutter)
                    .padding(.top, topPinned ? Spacing.tight : 8)
                    .padding(.bottom, Spacing.gutter)
                    .overlay(alignment: .bottom) {
                        Color.canvasClear.frame(height: 1).id(Self.liveEndID).accessibilityHidden(true)
                    }
                    .coordinateSpace(name: NoteHeader.readingContentSpace)
                    .meetingReadableWidth()
                }
                .accessibilityIdentifier("noteReadingScroll")
                .meetingScrollEdge()
                .scrollPosition($scrollPosition)
                .onScrollGeometryChange(for: ScrollMetrics.self) { ScrollMetrics($0) } action: { _, metrics in
                    geometry.offset = metrics.offset; geometry.top = metrics.top
                    geometry.height = metrics.height; geometry.maxOffset = metrics.maxOffset
                    contentScrolled = metrics.offset + metrics.top > 0.5
                    if (handoff.pendingRestoration == nil || retainsPrevious), !activeTranscript.isEmpty, !mode.showsReading {
                        let rawFrames = geometry.frames.mapValues { (minY: Double($0.minY), maxY: Double($0.maxY)) }
                        if let visible = TranscriptScrollAnchor.visibleAnchor(
                            in: activeTranscript, frames: rawFrames,
                            topInset: Double(metrics.top), viewportHeight: Double(metrics.height)
                        ) {
                            geometry.visibleAnchor = visible
                            if retainsPrevious, draftFollow.userScrolling {
                                handoff.navigated(to: visible, retainingPrevious: true)
                            }
                        }
                    }
                    if !pinned, let visible = geometry.titleVisibility.scrolled(offset: Double(metrics.offset), topInset: Double(metrics.top)) {
                        titleVisibilityChanged?(visible)
                    }
                }
                // Any live/draft change that makes the list taller scrolls to the end while auto-follow sticks.
                // Initial mount (old == 0) does not scroll on opening.
                .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height } action: { old, new in
                    if mode.isLive, !activeTranscript.isEmpty, old > 0, new > old {
                        scrollToLiveEndIfFollowing(proxy)
                    }
                }
                .onScrollPhaseChange { old, new, context in
                    if new == .interacting { updateHandoffForNavigation(to: nil) }
                    if mode.hasPlayer {
                        model.scrolled(PlaybackFollow.Scrolling(new), playing: playback.owns(note.id) && playback.controls.isPlaying)
                    }
                    if tracksLiveScroll {
                        if new == .interacting { draftFollow.scrollBegan() }
                        if new == .idle, old == .interacting || old == .decelerating {
                            let geo = context.geometry
                            let visibleHeight = geo.containerSize.height - geo.contentInsets.top - geo.contentInsets.bottom
                            draftFollow.scrollEnded(atEnd: DraftFollow.isAtEnd(
                                offset: geo.contentOffset.y + geo.contentInsets.top,
                                visibleHeight: visibleHeight,
                                contentHeight: geo.contentSize.height))
                        }
                    }
                    if retainsPrevious, !activeTranscript.isEmpty,
                       new == .idle, old == .interacting || old == .decelerating {
                        let geo = context.geometry
                        let visibleHeight = geo.containerSize.height - geo.contentInsets.top - geo.contentInsets.bottom
                        let rawFrames = geometry.frames.mapValues { (minY: Double($0.minY), maxY: Double($0.maxY)) }
                        let settled = TranscriptScrollAnchor.visibleAnchor(
                            in: activeTranscript, frames: rawFrames,
                            topInset: Double(geo.contentInsets.top), viewportHeight: Double(visibleHeight)
                        ) ?? geometry.visibleAnchor
                        if let settled {
                            geometry.visibleAnchor = settled
                            updateHandoffForNavigation(to: settled)
                        }
                    }
                    if uiTesting {
                        // A gesture that reaches a boundary can track without entering .interacting.
                        if new == .tracking || new == .interacting { userScrollInFlight = true }
                        if new == .idle, userScrollInFlight {
                            completedScrolls += 1
                            userScrollInFlight = false
                        }
                    }
                }
                .onChange(of: followLiveTrigger) { _, _ in
                    handoff.followLive()
                    if currentTranscriptSource != .none {
                        lastTranscriptSource = currentTranscriptSource
                    }
                    scrollToLiveEnd(proxy)
                }
                .onChange(of: pinned) { _, isPinned in
                    if isPinned { titleVisibilityChanged?(true) }
                }
                .onChange(of: mode) { old, new in
                    handoff.modeChanged(from: old, to: new, shown: activeTranscript, following: draftFollow.sticks)
                    if (old == .recording || old.showsDraft), !draftFollow.sticks, handoff.retentionAnchor == nil {
                        let rawFrames = geometry.frames.mapValues { (minY: Double($0.minY), maxY: Double($0.maxY)) }
                        let liveAnchor = TranscriptScrollAnchor.visibleAnchor(
                            in: activeTranscript, frames: rawFrames,
                            topInset: Double(geometry.top), viewportHeight: Double(geometry.height)
                        )
                        if let anchor = liveAnchor ?? geometry.visibleAnchor {
                            handoff.begin(at: anchor)
                        }
                    }
                }
                .onChange(of: currentTranscriptSource, initial: true) { _, next in
                    if next != .none, handoff.pendingRestoration == nil {
                        lastTranscriptSource = next
                    }
                }
                .task(id: handoffRestoreKey) {
                    guard handoffRestoreKey != nil, let anchor = handoff.pendingRestoration else { return }
                    guard let target = anchor.targetTurnID(in: activeTranscript) else {
                        handoff.finishRestoration()
                        lastTranscriptSource = currentTranscriptSource
                        return
                    }
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    scrollWithoutAnimation(target, proxy: proxy)
                    // When a replacement transcript (e.g. ReadingTranscript) mounts in the same frame that
                    // pinsLiveHeader changes, SwiftUI/UIKit can finish laying out its LazyVStack on the next
                    // display frames; re-apply scrollTo until the target is in the visible viewport.
                    for _ in 0..<10 {
                        try? await Task.sleep(for: .milliseconds(50))
                        guard !Task.isCancelled else { return }
                        if isTurnInViewport(target) { break }
                        scrollWithoutAnimation(target, proxy: proxy)
                    }
                    geometry.visibleAnchor = TranscriptScrollAnchor(
                        turnID: target,
                        time: activeTranscript.turnStart(target) ?? anchor.time
                    )
                    handoff.finishRestoration()
                    lastTranscriptSource = currentTranscriptSource
                }
                // Also on the first value: a search the Library opened scrolls to its first match.
                .task(id: currentMatch) {
                    guard let currentMatch else {
                        let found = lastRevealedMatchTurnID
                        lastRevealedMatchTurnID = nil
                        if retainsPrevious, model.screen.search == nil, let found {
                            await settleMatch(found, closing: true, proxy: proxy)
                        }
                        return
                    }
                    let targetAnchor = anchor(for: currentMatch.turnID)
                    if let targetAnchor { geometry.visibleAnchor = targetAnchor }
                    updateHandoffForNavigation(to: targetAnchor)
                    if tracksLiveScroll { draftFollow.pause() }
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    reveal(currentMatch, proxy: proxy)
                    await settleMatch(currentMatch.turnID, closing: false, proxy: proxy)
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { areaHeight = $0 }
        .overlay(alignment: .topLeading) {
            UITestStateMarker(identifier: "readingScrollCompleted",
                              value: "\(completedScrolls):\(model.screen.follow.following)")
            UITestStateMarker(identifier: "meetingTitleGeometry",
                              value: "bottom=\(geometry.titleContentBottom ?? -1) offset=\(geometry.offset) inset=\(geometry.top) model=\(geometry.titleVisibility.isVisible) header=\(headerTitleVisible)")
        }
        #if DEBUG
        .overlay(alignment: .bottomLeading) {
            if tracksLiveScroll {
                UITestStateMarker(identifier: "draftFollow",
                                  value: "scrolling=\(draftFollow.userScrolling),following=\(draftFollow.followsNewText)")
            }
        }
        #endif
    }

    private func pinnedHeaderAndStrip(includesHeader: Bool) -> some View {
        VStack(alignment: .leading, spacing: Spacing.row) {
            if includesHeader {
                headerView(tracksCollapse: false)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
            }
            if mode == .recording {
                RecordingStatusStrip(screen: recording.screen, compact: !includesHeader)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                        if includesHeader { stripHeight = $0 }
                    }
            } else if mode == .processing {
                TranscribingStatusView(noteID: note.id, openDetails: openDetails, stop: model.stopJob)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { stripHeight = $0 }
            }
        }
    }

    private func headerView(tracksCollapse: Bool) -> some View {
        NoteHeader(note: note, subtitle: subtitle, speakers: activeTranscript.headerSpeakers,
                   speakersRenamable: speakersRenamable,
                   nameSpeaker: { model.speakerTapped($0) },
                   openSpeakers: mode.showsReading ? { model.perform(.speakers) } : nil,
                   renameTitle: { model.perform(.rename) },
                   headerTitleVisible: tracksCollapse ? headerTitleVisible : true,
                   titleContentBottomChanged: tracksCollapse ? { bottom in
                       geometry.titleContentBottom = bottom
                       if let visible = geometry.titleVisibility.measured(bottom: Double(bottom)) {
                           titleVisibilityChanged?(visible)
                       }
                   } : nil)
    }

    private func scrollToLiveEndIfFollowing(_ proxy: ScrollViewProxy) {
        guard draftFollow.followsNewText else { return }
        scrollToLiveEnd(proxy, recordingUpdate: mode == .recording)
    }

    private func scrollToLiveEnd(_ proxy: ScrollViewProxy, recordingUpdate: Bool = false) {
        // Keep the full movement for a deliberate jump. New speech usually moves only a few lines.
        let animation: Animation = recordingUpdate ? .easeOut(duration: 0.14) : .default
        withAnimation(reduceMotion ? nil : animation) {
            if #available(iOS 26.0, *) {
                scrollPosition.scrollTo(edge: .bottom)
            } else {
                proxy.scrollTo(Self.liveEndID, anchor: .bottom)
            }
        }
    }

    private func scrollWithoutAnimation(_ turnID: String, proxy: ScrollViewProxy) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            proxy.scrollTo(turnID, anchor: .center)
        }
    }

    /// Lazy rows can land short of a distant match. Dismissing Find can also move an initially visible
    /// result when the keyboard leaves and the live header moves out of the scroll view.
    private func settleMatch(_ id: String, closing: Bool, proxy: ScrollViewProxy) async {
        for _ in 0..<10 {
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled, !draftFollow.userScrolling else { return }
            if closing {
                guard model.screen.search == nil, handoff.retentionAnchor?.turnID == id else { return }
            }
            if !isTurnInViewport(id) {
                scrollWithoutAnimation(id, proxy: proxy)
            } else if !closing {
                return
            }
        }
    }

    private func isTurnInViewport(_ turnID: String) -> Bool {
        guard let frame = geometry.frames[turnID], geometry.height > 0 else { return false }
        let top = frame.minY - geometry.top
        let bottom = frame.maxY - geometry.top
        return bottom > 0 && top < geometry.height
    }

    /// Scrolls the current search match into the middle of the pane, unless its line is in view already on the
    /// same turn (moving to a different turn always scrolls so an in-flight animation to an earlier keystroke's
    /// match cannot carry the viewport away); without animation under Reduce Motion or when the target turn is
    /// not yet laid out in the `LazyVStack` (an animated `scrollTo` commits to a single estimated offset and can
    /// land short).
    private func reveal(_ match: TranscriptMatch, proxy: ScrollViewProxy) {
        let sameTurn = lastRevealedMatchTurnID == match.turnID
        lastRevealedMatchTurnID = match.turnID
        let frame = geometry.frames[match.turnID]
        if sameTurn, let turn = activeTranscript.turn(match.turnID), let frame {
            let fraction = turn.text.isEmpty ? 0 : Double(match.range.lowerBound) / Double(turn.text.count)
            let lineY = frame.minY - geometry.top + frame.height * fraction
            if PlaybackFollow.isInView(lineY: lineY, lineHeight: Self.lineHeight, height: geometry.height) { return }
        }
        if reduceMotion || frame == nil {
            scrollWithoutAnimation(match.turnID, proxy: proxy)
        } else {
            withAnimation(.default) { proxy.scrollTo(match.turnID, anchor: .center) }
        }
    }
}

/// What auto-follow needs to know about the scroll view: its offset, the top inset (the search bar and the
/// navigation bar), the height between the insets, and the largest offset.
private struct ScrollMetrics: Equatable {
    var offset: CGFloat
    var top: CGFloat
    var height: CGFloat
    var maxOffset: CGFloat

    init(_ geometry: ScrollGeometry) {
        let insets = geometry.contentInsets
        offset = geometry.contentOffset.y
        top = insets.top
        height = max(0, geometry.containerSize.height - insets.top - insets.bottom)
        maxOffset = max(-insets.top, geometry.contentSize.height + insets.bottom - geometry.containerSize.height)
    }
}

extension PlaybackFollow.Scrolling {
    init(_ phase: ScrollPhase) {
        switch phase {
        case .interacting: self = .dragging
        case .idle: self = .idle
        default: self = .moving
        }
    }
}
