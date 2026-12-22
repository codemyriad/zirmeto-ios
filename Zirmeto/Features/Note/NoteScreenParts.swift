import SwiftUI
import ZirmetoEngine
import ZirmetoNotebook

// The parts of the Note screen that follow fast-changing state (the playback position, the job's progress, the
// recording) live in their own views, so that state redraws them and not the screen around them.

/// The banners of the note (the catalogue's, from `NoteBanners`), then the iOS notices: no speakers found, and the
/// playback failure, the one fact here that moves with the player. Only `PlaybackFailedNotice` reads the player, so a
/// playback tick does not draw the banners again.
struct NoteBannersView: View {
    let note: Note
    let job: Job?
    let mode: NoteMode
    let facts: NoteBannerFacts
    let act: (BannerSpec, BannerAction) -> Void
    let dismiss: (BannerSpec) -> Void

    var body: some View {
        #if DEBUG
        let _ = RenderProbe.rendered("banners")
        #endif
        BannerList(specs: NoteBanners.banners(note, job: job, mode: mode, facts: facts,
                                              failureText: \.transcriptionMessage, unplayableText: \.bannerText),
                   fillsFirstAction: !(mode.hasPlayer && note.audio.isPlayable),
                   onAction: act, onDismiss: dismiss)
        if NoteBanners.noSpeakers(note, job: job) {
            NoticeCard(title: JobFailure.empty.speakerAnalysisMessage, symbol: "person.2.slash")
        }
        if NoteBanners.transcribedByFallback(note, job: job) {
            // cassini-ux `models.parakeetUltra.noteFallback`.
            NoticeCard(title: String(localized: "Parakeet Ultra couldn’t run on this device for this recording, so Whistle transcribed it.",
                                     table: "Notices"))
                .accessibilityIdentifier("notice.parakeetFallback")
        }
        if mode.hasPlayer { PlaybackFailedNotice(noteID: note.id) }
    }
}

/// "This audio can’t be played" while the note's own player has failed.
private struct PlaybackFailedNotice: View {
    let noteID: UUID
    @Environment(PlaybackStore.self) private var playback

    var body: some View {
        if playback.failed(noteID) {
            NoticeCard(title: String(localized: "This audio can’t be played", table: "Playback"), symbol: "waveform.slash")
        }
    }
}

/// While a recording runs the player is closed; while the note's own recording is saved, its compact copy is made.
struct RecordingNotices: View {
    let noteID: UUID
    @Environment(RecordingStore.self) private var recording

    var body: some View {
        if recording.finishingNoteID == noteID {
            HStack(spacing: 12) {
                ProgressView()
                Text("Saving a compact copy. Your original audio is safe.", tableName: "Note")
                    .font(.subheadline).foregroundStyle(Color.muted)
            }
        }
        if recording.state.isActive, recording.state.activeRecording?.noteID != noteID {
            NoticeCard(title: String(localized: "Stop recording to listen to this note.", table: "Note"), symbol: "mic")
        }
    }
}

/// The player bar, usable while this screen's note owns the player.
struct NotePlayerBar: View {
    let note: Note
    let markMoment: (TimeInterval) -> Void
    @Environment(PlaybackStore.self) private var playback

    var body: some View {
        PlaybackBar(note: note, markMoment: markMoment)
            .disabled(playback.isBlocked || !playback.owns(note.id))
    }
}

/// The Follow playback chip, while the note plays with auto-follow paused.
struct FollowChipHost: View {
    let noteID: UUID
    let follow: PlaybackFollow
    let resume: () -> Void
    @Environment(PlaybackStore.self) private var playback

    var body: some View {
        if follow.showsChip(playing: playback.owns(noteID) && playback.controls.isPlaying) {
            FollowChip(action: resume).transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }
}

/// The draft of the running or paused job, with its names (`Transcript so far`).
struct RunningDraft: View {
    let model: NoteScreenModel
    let cache: TranscriptCache
    var fallbackTranscript: NoteTranscript = .empty
    var hits = TranscriptHits()
    var geometry: FollowGeometry?

    var body: some View {
        if let draft = model.shownDraft, !draft.words.isEmpty {
            let prepared = cache.draft(draft)
            DraftSection(draft: draft, transcript: prepared.isEmpty ? fallbackTranscript : prepared,
                         model: model, hits: hits, geometry: geometry)
                .task(id: draft) { await cache.prepareDraft(draft) }
        }
    }
}

/// "Transcript so far" and its paragraphs. While the job lets the draft be named, a speaker's header opens Name a
/// speaker and the compact inline "Is this Luca?" rows answer in the draft's names.
struct DraftSection: View {
    let draft: DraftState
    let transcript: NoteTranscript
    let model: NoteScreenModel
    var hits = TranscriptHits()
    var geometry: FollowGeometry?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(MeetingPhase1Copy.transcriptSoFar)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.ink)
                .accessibilityAddTraits(.isHeader)
            TranscriptList(transcript: transcript, hits: hits, style: .draft, renamable: draft.namingOpen,
                           actions: TranscriptActions(
                               nameSpeaker: { model.speakerTapped($0) },
                               answerSuggestion: { suggestion, yes in
                                   Task { await model.answer(suggestion, yes: yes) }
                               }),
                           geometry: geometry)
        }
        .accessibilityIdentifier("draftTranscript")
    }
}
