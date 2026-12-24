import SwiftUI
import ZirmetoEngine
import ZirmetoNotebook

/// Lightweight setup destination (`Route.recording`) shown on `Color.paper` before a live recording note exists
/// (microphone permission, starting capture, or could-not-start). As soon as capture creates the note, `RecordingStore`
/// replaces this route with `Route.note(noteID)` in the unified `NoteDetailView`.
struct RecordingSetupView: View {
    @Environment(RecordingStore.self) private var recording
    @Environment(Router.self) private var router

    private var screen: RecordingScreenModel { recording.screen }
    private var capturing: Bool { screen.phase == .recording || screen.phase == .paused }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.section) {
                    RecordingStatusStrip(screen: screen)
                    if let banner = screen.banner {
                        Banner(spec: banner, onAction: { screen.perform($0) })
                    }
                }
                .padding(.horizontal, Spacing.gutter)
                .padding(.top, Spacing.gutter)
                .padding(.bottom, Spacing.gutter)
                .meetingReadableWidth()
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.paper.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            RecordingBottomDock(screen: screen, capturing: capturing, bookmarkCount: 0, markMoment: { recording.addBookmark() })
        }
        .onAppear { screen.appeared() }
        .onDisappear {
            if !router.path.contains(.recording) {
                screen.cancelPendingStart()
            }
        }
    }
}

/// Compact pinned status strip under `NoteHeader` while recording: red dot (or hollow ring when paused) + status,
/// live elapsed timer, compact 7-second waveform, and recording hint/caption. Uses semantic light/dark tokens on
/// `Color.paper` so Recording matches Transcribing and Completed without a dark-to-light flash.
struct RecordingStatusStrip: View {
    let screen: RecordingScreenModel
    var compact = false
    @Environment(\.dynamicTypeSize) private var dynamicType

    private var isPaused: Bool { screen.phase == .paused }
    private var showsStatus: Bool { screen.phase == .recording || screen.phase == .paused }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 0 : 10) {
            if !compact, dynamicType.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    if showsStatus { RecordingStatus(isPaused: isPaused) }
                    RecordingTimer(screen: screen)
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    if showsStatus { RecordingStatus(isPaused: isPaused) }
                    Spacer(minLength: 8)
                    RecordingTimer(screen: screen)
                }
            }
            if !compact {
                LiveRecordingWaveform(screen: screen, compact: true)
                RecordingCaption(screen: screen)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge).accessibilityShowsLargeContentViewer()
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recordingStatusStrip")
    }
}

/// Pinned bottom dock for active Recording (same bottom dock slot as `PlaybackBar`):
/// Mark a moment with live count above All meetings / Stop (centred) / Pause or Resume (L-49).
/// When `compact` is true (e.g. while in-meeting Search is focused with the keyboard visible), keeps
/// Mark a moment, Stop, and Pause/Resume pinned in a single compact row.
struct RecordingBottomDock: View {
    let screen: RecordingScreenModel
    let capturing: Bool
    let bookmarkCount: Int
    var compact = false
    let markMoment: () -> Void
    @State private var bookmarkFeedback = 0

    var body: some View {
        Group {
            if compact {
                HStack(spacing: 10) {
                    markMomentButton(compact: true)
                    Spacer(minLength: 4)
                    stopButton(compact: true)
                    compactPauseResumeButton
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            } else {
                VStack(spacing: 12) {
                    markMomentButton(compact: false)
                    RecordingControls(isPaused: screen.phase == .paused, capturing: capturing,
                                      allMeetings: screen.minimise, pauseOrResume: screen.pauseOrResume, stop: screen.finish)
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 16)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge).accessibilityShowsLargeContentViewer()
        .meetingReadableWidth()
        .background(Color.paper.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) {
            Rectangle().fill(Color.lineSoft).frame(height: 1).accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("recordingBottomDock")
    }

    private func markMomentButton(compact: Bool) -> some View {
        Button {
            let markedAt = screen.elapsed
            markMoment()
            bookmarkFeedback += 1
            AccessibilityNotification.Announcement(MeetingPhase1Copy.markedMomentAtA11y(TimeText.clock(markedAt))).post()
        } label: {
            HStack(spacing: compact ? 6 : 8) {
                Image(systemName: "bookmark")
                if !compact {
                    Text(MeetingPhase1Copy.markDuringRecording)
                }
                if bookmarkCount > 0 {
                    Text(bookmarkCount.formatted(.number))
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(Color.ink)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.ink.opacity(0.12), in: Capsule())
                        .accessibilityIdentifier("markMomentCount")
                }
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(Color.ink)
            .padding(.horizontal, compact ? 14 : 18)
            .frame(minWidth: HitTarget.minimum, minHeight: HitTarget.minimum)
            .background(Color.ink.opacity(0.08), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!capturing)
        .opacity(capturing ? 1 : 0.38)
        .sensoryFeedback(.success, trigger: bookmarkFeedback)
        .accessibilityLabel(MeetingPhase1Copy.markDuringRecording)
        .accessibilityIdentifier("markMomentButton")
    }

    private func stopButton(compact: Bool) -> some View {
        Button(action: screen.finish) {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 3).fill(Color.onRecord).frame(width: 14, height: 14)
                Text(MeetingPhase1Copy.stop).font(.headline)
            }
            .foregroundStyle(Color.onRecord)
            .padding(.horizontal, compact ? 18 : 24)
            .frame(minHeight: compact ? HitTarget.minimum : StopPill.height)
            .background(Color.record, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!capturing).opacity(capturing ? 1 : 0.38)
        .accessibilityIdentifier("stopRecording")
        .layoutPriority(1)
    }

    private var compactPauseResumeButton: some View {
        let isPaused = screen.phase == .paused
        return Button(action: screen.pauseOrResume) {
            Group {
                if isPaused { Circle().fill(Color.record).frame(width: 16, height: 16) }
                else { Image(systemName: "pause.fill").font(.body).foregroundStyle(Color.ink) }
            }
            .frame(width: HitTarget.minimum, height: HitTarget.minimum)
            .overlay(Circle().strokeBorder(Color.line, lineWidth: 1))
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!capturing).opacity(capturing ? 1 : 0.38)
        .accessibilityLabel(isPaused ? Text("Resume recording", tableName: "Recording") : Text("Pause recording", tableName: "Recording"))
        .accessibilityIdentifier("pauseResumeRecording")
    }
}

private struct RecordingCaption: View {
    let screen: RecordingScreenModel

    var body: some View {
        let lines = captionLines
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.caption)
                        .foregroundStyle(Color.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var captionLines: [String] {
        switch screen.phase {
        case .needsPermission: []
        case .starting: [String(localized: "Starting the microphone…", table: "Recording")]
        case .stopping: [String(localized: "Saving the recording…", table: "Recording")]
        case .recording, .paused: RecordingCopy.hintLines(screen.space)
        }
    }
}

/// The live dot (a hollow ring while paused) and "Recording" or "Paused".
private struct RecordingStatus: View {
    let isPaused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if isPaused { Circle().strokeBorder(Color.muted, lineWidth: 1.5) }
                else { Circle().fill(Color.record) }
            }
            .frame(width: 10, height: 10)
            Text(RecordingCopy.status(paused: isPaused))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isPaused ? Color.muted : Color.recordInk)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel(Text("Recording status", tableName: "Recording"))
        .accessibilityValue(RecordingCopy.status(paused: isPaused))
    }
}

private struct RecordingTimer: View {
    let screen: RecordingScreenModel

    var body: some View {
        let elapsed = screen.elapsed
        Text(TimeText.clock(elapsed))
            .font(.title3.weight(.semibold)).monospacedDigit()
            .foregroundStyle(Color.ink)
            .minimumScaleFactor(0.75).lineLimit(1)
            .accessibilityLabel(Text("Recording duration", tableName: "Recording"))
            .accessibilityValue(RecordingCopy.spoken(elapsed))
            .accessibilityIdentifier("recordingTimer")
    }
}

/// All meetings on the left, the red Stop pill in the centre and Pause or Resume on the right (L-49). Stop sends the
/// existing finish; it and Pause or Resume are disabled until the capture runs and while it is saved, and All meetings
/// always works.
private struct RecordingControls: View {
    let isPaused: Bool
    let capturing: Bool
    let allMeetings: () -> Void
    let pauseOrResume: () -> Void
    let stop: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            SideControl(label: Text(MeetingPhase1Copy.allMeetings), action: allMeetings) {
                Image(systemName: "list.bullet").font(.title3).foregroundStyle(Color.ink)
            }
            .accessibilityHint(Text("The recording continues.", tableName: "Recording"))
            .accessibilityIdentifier("recordingAllMeetings")
            .frame(maxWidth: .infinity)
            Button(action: stop) {
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 3).fill(Color.onRecord).frame(width: 14, height: 14)
                    Text(MeetingPhase1Copy.stop).font(.headline)
                }
                .foregroundStyle(Color.onRecord)
                .padding(.horizontal, 24).frame(minHeight: StopPill.height)
                .background(Color.record, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(!capturing).opacity(capturing ? 1 : 0.38)
            .accessibilityIdentifier("stopRecording")
            .layoutPriority(1)
            SideControl(label: Text(isPaused ? MeetingPhase1Copy.resume : MeetingPhase1Copy.pause), action: pauseOrResume) {
                if isPaused { Circle().fill(Color.record).frame(width: 18, height: 18) }
                else { Image(systemName: "pause.fill").font(.title3).foregroundStyle(Color.ink) }
            }
            .disabled(!capturing).opacity(capturing ? 1 : 0.38)
            .accessibilityLabel(isPaused ? Text("Resume recording", tableName: "Recording") : Text("Pause recording", tableName: "Recording"))
            .accessibilityIdentifier("pauseResumeRecording")
            .frame(maxWidth: .infinity)
        }
    }
}

/// The Stop pill's height: the drawn 48 pt, growing with the text.
private enum StopPill { static let height: CGFloat = 48 }

/// A 52 pt outlined circle with its label below, as Android's side controls.
private struct SideControl<Glyph: View>: View {
    let label: Text
    let action: () -> Void
    @ViewBuilder let glyph: () -> Glyph

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                glyph().frame(width: 52, height: 52)
                    .overlay(Circle().strokeBorder(Color.line, lineWidth: 1))
                label.font(.footnote).foregroundStyle(Color.muted).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Live "Transcript so far" section shown inside the unified `NoteDetailView` scroll view during active recording.
struct RecordingLiveTranscriptSection: View {
    let transcript: NoteTranscript
    var hits = TranscriptHits()
    var geometry: FollowGeometry?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(MeetingPhase1Copy.transcriptSoFar)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.ink)
                .accessibilityAddTraits(.isHeader)
            TranscriptList(transcript: transcript, hits: hits, style: .draft, renamable: false, geometry: geometry)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("recordingLiveTranscript")
    }
}
