import SwiftUI
import ZirmetoEngine
import ZirmetoNotebook

/// The unified Meeting screen across Recording, Transcribing, and Completed (and Queued, Paused, Failed, Audio-only,
/// Unplayable): one destination on `Color.paper` whose body follows `NoteMode`.
///
/// Two state-specific slots frame one shared scroll view:
/// - Compact pinned status strip under `NoteHeader`: Recording (red dot + timer + waveform), Transcribing (progress +
///   ETA + Stop), Completed (hidden).
/// - Bottom dock: Recording (Mark a moment with live count + Stop / Pause / All meetings), Completed (`PlaybackBar` +
///   Mark this moment), Transcribing (hidden).
///
/// The rules are the pure `NoteMode`, `NoteBanners`, `NoteTranscripts`, `DraftFollow`, and `NoteScreenState`
/// (`ZirmetoNotebook`); `NoteScreenModel` keeps screen state and runs effects; this view never reads the playback
/// position or meter samples itself so fast ticks redraw only their own subviews.
struct NoteDetailView: View {
    let noteID: UUID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(ProcessingStore.self) private var processing
    @Environment(RecordingStore.self) private var recording
    @Environment(Router.self) private var router
    @Environment(VoicesStore.self) private var voices
    @Environment(SettingsStore.self) private var settings
    @Environment(TrashService.self) private var trash
    @Environment(ErrorPresenter.self) private var errors
    @Environment(\.scenePhase) private var scenePhase
    @State private var visible = false
    @State private var overlayReady = false
    @Environment(\.clock) private var clock
    @Environment(\.calendar) private var calendar
    @State private var model: NoteScreenModel
    @State private var cache = TranscriptCache()
    @State private var matchPreparation: (key: TranscriptCache.SearchKey, task: Task<Void, Never>)?
    @State private var retainedTranscript: NoteTranscript = .empty
    @State private var handoff = TranscriptHandoff()
    @State private var draftFollow = DraftFollow()
    @State private var followLiveTrigger = 0
    @State private var headerTitleVisible = true
    @State private var transcribingDetailsOpen = false
    @State private var exportOpen = false
    @State private var exportPresented = false
    @State private var findFieldFocused = false

    init(model: @autoclosure () -> NoteScreenModel) {
        let model = model()
        self.noteID = model.noteID
        _model = State(initialValue: model)
    }

    /// Read the current route when appearing; a reused destination can retain old initializer arguments.
    private var requestedStart: NoteStartAction? {
        guard case .note(_, _, let start)? = router.path.last(where: { $0.noteID == noteID }) else { return nil }
        return start
    }

    private var note: Note? { model.note }
    private var job: Job? { model.job }
    /// Why the transcript cannot be changed now.
    private var readOnly: ReadOnlyReason? { model.readOnly }

    private var currentMode: NoteMode? {
        guard let note else { return nil }
        return NoteMode.of(note, job: job, ahead: processing.state.ahead(of: noteID) ?? 0)
    }

    var body: some View {
        #if DEBUG
        let _ = RenderProbe.rendered("screen")
        #endif
        @Bindable var model = model
        let note = self.note
        let mode = currentMode
        let sealedKey = note.map {
            TranscriptCache.SealedKey($0, voices: voices.savedVoices,
                suggestions: readOnly == nil ? voices.suggestions(for: $0) : [])
        }
        let speakerCount = cache.speakerCount(mode: mode, draft: model.shownDraft, sealed: sealedKey)
        Group {
            if let note, let mode, let sealedKey {
                content(note, mode: mode, sealedKey: sealedKey)
            } else {
                ContentUnavailableView(NoteCopy.unavailableTitle, systemImage: "waveform.slash",
                                       description: Text(NoteCopy.unavailableBody))
            }
        }
        .background(Color.paper)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: model.playerKey) { model.updatePlayer() }
        .task(id: model.savedDraftKey) { await model.loadSavedDraft() }
        .onDisappear { visible = false; model.disappeared() }
        .onAppear {
            model.appeared(start: requestedStart)
            if currentMode == .recording || recording.finishingNoteID == noteID { recording.screen.appeared() }
            visible = true
        }
        .onChange(of: recording.screen.phase) { old, new in
            guard currentMode == .recording, old != new, new == .recording || new == .paused else { return }
            AccessibilityNotification.Announcement(RecordingCopy.status(paused: new == .paused)).post()
        }
        .onChange(of: shouldAskVoices(speakerCount: speakerCount), initial: true) { _, ask in
            if ask { model.sheet = .voicesQuestion }
        }
        .onChange(of: currentMode == .processing) { _, isProcessing in
            if !isProcessing { transcribingDetailsOpen = false }
        }
        .onChange(of: model.sheet != nil) { _, hasSheet in
            if hasSheet { transcribingDetailsOpen = false }
        }
        .onChange(of: router.session(noteID).opening) { _, _ in
            // The reused destination can still carry its previous route arguments during this update.
            guard case .note(_, let query, let start)? = router.path.last(where: { $0.noteID == noteID }) else { return }
            model.reopened(query: query, start: start)
        }
        .onChange(of: NoteScreenState.isGone(note)) { _, gone in if gone { router.close(noteID: noteID) } }
        .onChange(of: model.screen.search?.query) { _, query in router.keepSearch(query, for: noteID) }
        .backButtonTitle(router.below(noteID: noteID) == .library ? MeetingPhase1Copy.allMeetings : nil,
                         accessibilityLabel: router.below(noteID: noteID) == .library ? MeetingPhase1Copy.backToAllMeetings : nil,
                         displayMode: router.below(noteID: noteID) == .library ? .minimal : .default)
        .sheet(isPresented: Binding(
            get: { transcribingDetailsOpen && model.sheet == nil && currentMode == .processing },
            set: { transcribingDetailsOpen = $0 }
        )) {
            TranscribingDetailsSheet(noteID: noteID, stop: model.stopJob, cancelDownload: model.cancelJobDownload)
        }
        .noteSheetsAndDialogs(model: model, cache: cache)
        .keepsNoteOverlay(noteID: noteID, note: note, readOnly: readOnly, sheet: $model.sheet, draft: $model.sheetDraft,
                          dialog: $model.screen.dialog, ready: $overlayReady)
        .shareSheet(item: $model.shareItem)
        #if DEBUG
        .overlay(alignment: .topLeading) {
            if let count = speakerCount {
                UITestStateMarker(identifier: "voicesQuestionState",
                    value: "speakers=\(count);answered=\(settings.voiceSetupAnswered);remember=\(settings.rememberPeopleIName);auto=\(settings.automaticallyNameVoices)")
            }
        }
        #endif
    }

    private func shouldAskVoices(speakerCount: Int?) -> Bool {
        // No separate recognition opt-in once the unified three-model setup is consented (D-1662 / D-1665).
        guard !settings.voiceSetupAnswered, !settings.speakerDownloadsAllowed else { return false }
        return VoicesQuestion.shouldAsk(answered: settings.voiceSetupAnswered, speakerCount: speakerCount,
            visible: visible && scenePhase == .active && router.path.last?.noteID == noteID,
            writable: !voices.isReadOnly, overlayReady: overlayReady,
            obstructed: model.sheet != nil || model.screen.dialog != nil || model.shareItem != nil
                || model.exportingDocument || model.exportingFile || exportOpen || exportPresented
                || transcribingDetailsOpen || trash.stopConfirmation != nil
                || errors.current != nil || recording.state.inProgress)
    }

    // MARK: Content

    private func content(_ note: Note, mode: NoteMode, sealedKey: TranscriptCache.SealedKey) -> some View {
        let sealedTranscript = mode.showsReading ? cache.sealed(sealedKey) : .empty
        let primaryTranscript: NoteTranscript = if mode == .recording {
            recording.screen.liveTranscript.noteID == noteID ? recording.screen.liveTranscript.transcript : .empty
        } else if mode.showsDraft {
            model.shownDraft.map { cache.draft($0) } ?? .empty
        } else if mode.showsReading {
            sealedTranscript
        } else {
            .empty
        }
        // Retain the last rendered transcript across Recording -> Queued/Transcribing (until the replacement draft
        // covers any held scroll passage, or the end for a reader who follows it) and Transcribing -> Completed (while
        // prepareSealed runs off-main) so the reader's passage never collapses or jumps away.
        let retainsPrevious = handoff.shouldRetainPrevious(
            retained: retainedTranscript,
            replacement: primaryTranscript,
            mode: mode,
            isQueuedOrFinishing: note.status == .queued || recording.finishingNoteID == noteID,
            hasSealedTranscript: !note.transcript.isEmpty,
            userScrolling: draftFollow.userScrolling,
            searchActive: model.screen.search != nil
        )
        let activeTranscript = retainsPrevious ? retainedTranscript : primaryTranscript
        let searchKey = TranscriptCache.SearchKey(activeTranscript, query: model.screen.search?.query ?? "")
        let matches = model.screen.search == nil ? [] : cache.matches(searchKey)
        let current = model.screen.search?.current(of: matches.count) ?? 0
        let subtitle = NoteSubtitle.of(note, mode: mode, now: clock.now, calendar: calendar)
        let openDetails = {
            model.sheet = nil
            transcribingDetailsOpen = true
        }
        let capturing = recording.screen.phase == .recording || recording.screen.phase == .paused
        return NoteReadingScroll(
            note: note, mode: mode, transcript: sealedTranscript, activeTranscript: activeTranscript,
            retainsPrevious: retainsPrevious,
            subtitle: subtitle, matches: matches, current: current, model: model, cache: cache,
            actions: transcriptActions, suggestion: { suggestionCard($0, in: sealedTranscript) },
            openDetails: openDetails, draftFollow: $draftFollow, handoff: $handoff,
            followLiveTrigger: followLiveTrigger,
            headerTitleVisible: headerTitleVisible, titleVisibilityChanged: { headerTitleVisible = $0 }
        )
        .onChange(of: primaryTranscript, initial: true) { _, next in
            if !next.isEmpty, !retainsPrevious { retainedTranscript = next }
        }
        .onChange(of: retainsPrevious) { _, stillRetaining in
            if !stillRetaining, !primaryTranscript.isEmpty { retainedTranscript = primaryTranscript }
        }
        .onChange(of: mode) { _, _ in
            if primaryTranscript.isEmpty && !retainsPrevious { retainedTranscript = .empty }
        }
        .task(id: mode.showsDraft ? model.shownDraft : nil) {
            if mode.showsDraft, let draft = model.shownDraft, !draft.words.isEmpty {
                await cache.prepareDraft(draft)
            }
        }
        .task(id: mode.showsReading ? sealedKey : nil) {
            if mode.showsReading { await cache.prepareSealed(sealedKey) }
        }
        .onChange(of: searchKey, initial: true) { _, key in
            prepareSearch(in: key.transcript)
        }
        .onDisappear {
            matchPreparation?.task.cancel()
            matchPreparation = nil
        }
        .overlay(alignment: .topLeading) {
            #if DEBUG
            // A new draft can be ready while the reader still sees the previous transcript.
            if mode.showsDraft, let last = primaryTranscript.turns.last?.words.last {
                UITestStateMarker(identifier: "preparedDraftLastIndex", value: String(last.sourceIndex))
            }
            #endif
            if let speechModels = processing.speechModels {
                // The diagnostics callback precedes .ended. Its flag alone does not mean the reading banners exist.
                if speechModels.suggestion.completedWhistle {
                    if mode.showsReading {
                        UITestStateMarker(identifier: "noteSuggestionDecision", value: "completed")
                    }
                } else if case .audioOnly = mode {
                    UITestStateMarker(identifier: "noteSuggestionDecision", value: "no-result")
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if model.screen.search != nil {
                InNoteSearchBar(query: searchQuery(in: activeTranscript), current: current, total: matches.count,
                                previous: { model.screen.search?.previous(of: matches.count) },
                                next: { model.screen.search?.next(of: matches.count) },
                                close: { model.screen.closeSearch() },
                                onFocusChange: { findFieldFocused = $0 })
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .meetingReadableWidth()
                    .background(Color.paper)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if let toast = model.speakerToast, let kind = toast.summary.toastKind {
                    let message = SpeakersCopy.toastMessage(kind)
                    Snackbar(message: message, actionTitle: SpeakersCopy.undo) {
                        model.undoSpeakerToast()
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                    .readableWidth()
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .task(id: toast.id) {
                        AccessibilityNotification.Announcement(message).post()
                        let duration = TrashPolicy.undoDuration(voiceOverRunning: voiceOver)
                        guard (try? await Task.sleep(for: duration, clock: .continuous)) != nil else { return }
                        model.dismissSpeakerToast(toast.id)
                    }
                    .accessibilityIdentifier("speakerUndoSnackbar")
                }
                if mode.isLive, draftFollow.showsFollowLive, !activeTranscript.isEmpty {
                    FollowLiveChip {
                        handoff.followLive()
                        draftFollow.resume()
                        followLiveTrigger += 1
                    }
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                } else {
                    FollowChipHost(noteID: noteID, follow: model.screen.follow) { model.resumeFollowing() }
                }
                if mode == .recording {
                    RecordingBottomDock(screen: recording.screen, capturing: capturing,
                                        bookmarkCount: note.bookmarks.count,
                                        compact: model.screen.search != nil && findFieldFocused,
                                        markMoment: { recording.addBookmark() })
                } else if mode.hasPlayer, note.audio.isPlayable, !(model.screen.search != nil && findFieldFocused) {
                    NotePlayerBar(note: note, markMoment: { model.markMoment(at: $0) })
                }
            }
            .animation(reduceMotion ? nil : .default, value: model.screen.follow)
            .animation(reduceMotion ? nil : .default, value: draftFollow.showsFollowLive)
            .animation(reduceMotion ? nil : .snappy, value: model.speakerToast?.id)
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                if !headerTitleVisible, !mode.isLive {
                    Text(note.title).font(.headline).foregroundStyle(Color.ink).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("noteCompactTitle")
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !activeTranscript.isEmpty {
                    Button(NoteCopy.searchInTranscript, systemImage: "magnifyingglass") { model.screen.openSearch() }
                        .foregroundStyle(Color.ink)
                        .tint(Color.ink)
                        .accessibilityIdentifier("searchTranscript")
                }
                NoteMenu(note: note, transcribeRow: TranscribeRow.of(note, job: job), transcribeAction: model.transcribeAction,
                         exportingDocument: model.exportingDocument || model.exportingFile,
                         exportOpen: $exportOpen, exportPresented: $exportPresented,
                         perform: { model.perform($0) })
                    .foregroundStyle(Color.ink)
                    .tint(Color.ink)
            }
        }
    }

    private func searchQuery(in transcript: NoteTranscript) -> Binding<String> {
        Binding(get: { model.screen.search?.query ?? "" }, set: { value in
            guard let search = model.screen.search, search.query != value else { return }
            model.screen.search?.setQuery(value)
            // On iOS 18 a burst of edits can leave a view task running only the penultimate query.
            prepareSearch(in: transcript)
        })
    }

    /// Coalesce the field edit with the render it triggers. A new transcript also reruns the current search.
    private func prepareSearch(in transcript: NoteTranscript) {
        let key = TranscriptCache.SearchKey(transcript, query: model.screen.search?.query ?? "")
        guard matchPreparation?.key != key else { return }
        matchPreparation?.task.cancel()
        matchPreparation = (key, Task { [cache] in await cache.prepareMatches(key) })
    }

    /// The paragraphs' callbacks. A paragraph that did not change keeps the callbacks it was made with, so they read
    /// the transcript and the read-only gate as they are when called, not as they were when it was drawn.
    private var transcriptActions: TranscriptActions {
        TranscriptActions(
            wordTap: { model.run(model.screen.wordTapped($0, in: cache.shownSealed)) },
            playTurn: { model.run(model.screen.playTurn($0, in: cache.shownSealed)) },
            nameSpeaker: { model.speakerTapped($0) },
            editPassage: { model.editPassage($0) },
            markMoment: { model.markMoment(at: $0) })
    }

    /// "Is this Luca?" above the first paragraph of a placeholder speaker a saved voice may be.
    private func suggestionCard(_ turn: NoteTurn, in transcript: NoteTranscript) -> AnyView? {
        guard readOnly == nil, !turn.allSuggestions.isEmpty else { return nil }
        return AnyView(VStack(spacing: 12) {
            ForEach(turn.allSuggestions, id: \.byteSpeakerID) { suggestion in
                let ordinal = transcript.speakers.firstIndex { Data($0.utf8) == Data(suggestion.speakerID.utf8) } ?? 0
                SuggestionCard(suggestion: suggestion, ordinal: ordinal, tint: transcript.speakerTint(for: suggestion.speakerID) ?? .stone, model: model)
            }
        })
    }
}

/// A section above the transcript: the status strip / Queued card, the chips (trust, version, speakers) or the banners.
/// The callbacks read the note and its job when called: an unchanged list keeps the ones it was made with.
struct NoteSectionView: View {
    let section: NoteSection
    let note: Note
    let mode: NoteMode
    let model: NoteScreenModel
    var openDetails: () -> Void = {}
    @Environment(ProcessingStore.self) private var processing
    @Environment(RecordingStore.self) private var recording

    private var noteID: UUID { note.id }

    var body: some View {
        switch section {
        case .card:
            if case .queued(let ahead, _) = mode {
                QueuedCard(ahead: ahead, model: model)
            } else if mode == .processing {
                TranscribingStatusView(noteID: noteID, openDetails: openDetails, stop: model.stopJob)
            }
        case .chips:
            if let chips = NoteChips.of(note), chips.trust != nil || chips.version != nil {
                NoteChipsRow(chips: chips, toggleTrust: { model.screen.toggleTrust() },
                             openVersions: { model.versionsTapped() })
            }
        case .banners:
            if mode == .recording || recording.screen.ended?.noteID == noteID,
               let banner = recording.screen.inNoteBanner(for: noteID) {
                Banner(spec: banner,
                       onAction: { recording.screen.perform($0) },
                       onDismiss: banner.dismissible ? { recording.screen.dismissEnded() } : nil)
            }
            RecordingNotices(noteID: noteID)
            if let speechModels = processing.speechModels, mode.showsReading {
                ParakeetSuggestionView(store: speechModels, placement: .afterWhistle)
            }
            NoteBannersView(note: note, job: model.job, mode: mode, facts: bannerFacts,
                            act: { _, action in model.bannerAction(action) },
                            dismiss: { model.dismiss($0) })
        }
    }

    private var bannerFacts: NoteBannerFacts {
        let state = processing.state
        let speakerDownload = NoteBanners.speakerDownloadState(processing.models.status(of: .speakers))
        return NoteBannerFacts(trustToggled: model.screen.trustToggled, queueHold: state.hold, waitingJobs: state.queue.count,
                               dismissed: model.screen.dismissed, speechInstallBytes: installBytes.speech,
                               speakersInstallBytes: installBytes.speakers,
                               speechUnavailableText: processing.models.speechUnavailability == .model ? NoteCopy.speechUnavailable : nil,
                               speakerModelsMissing: speakerDownload.missing, speakerModelsInstalling: speakerDownload.installing)
    }

    /// The free-space figures of a model download that failed for want of room: Parakeet's (nil keeps the estimate of
    /// Apple's assets) and the speaker models' (an Identify speakers). Read only for that banner: they look at the
    /// model files.
    private var installBytes: (speech: Int64?, speakers: Int64?) {
        guard case .download(.notEnoughStorage)? = model.job?.failure else { return (nil, nil) }
        let models = processing.models
        return (models.speechRecognizer == .parakeet ? models.speechInstallBytes : nil, models.speakersInstallBytes)
    }
}
