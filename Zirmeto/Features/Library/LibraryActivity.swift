import SwiftUI
import ZirmetoEngine
import ZirmetoNotebook

/// Download bytes in a banner never invalidate the Library's list or its context menus.
struct LibraryNotices: View {
    let facts: LibraryFacts
    let importAudio: () -> Void
    @Environment(NoticesStore.self) private var notices

    var body: some View {
        BannerList(specs: notices.library(facts).filter { $0.kind != .libEmpty },
                   onAction: { spec, action in notices.perform(action, on: spec, chooseFile: importAudio) },
                   onDismiss: notices.dismiss)
    }
}

/// The Library retains its recording card and standalone model download banner. Meeting jobs stay in their rows.
struct LibraryActivity: View {
    @Environment(LibraryScreenModel.self) private var model
    @Environment(RecordingStore.self) private var recording

    var body: some View {
        if let card = model.recordingCard {
            RecordingCard(card: card) { recording.returnToRecording() }
        }
        if let banner = model.progress, banner.noteID == nil {
            ProgressBannerCard(banner: banner) { model.openProgress() }
        }
    }
}

/// "Recording · Standup" with the elapsed time and "Tap to return".
struct RecordingCard: View {
    let card: LibraryMapping.RecordingCard
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 14) {
                Image(systemName: card.paused ? "pause.circle" : "waveform.circle.fill").font(.title).foregroundStyle(Color.recordInk)
                VStack(alignment: .leading, spacing: 4) {
                    Text(LibraryCopy.recordingCard(card.title, paused: card.paused))
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                    Text(LibraryCopy.tapToReturn).font(.caption).foregroundStyle(Color.muted)
                }
                Spacer(minLength: 8)
                Text(TimeText.clock(card.elapsed)).font(.body.monospacedDigit())
            }
            .foregroundStyle(Color.ink).padding(18)
            .background(Color.surface, in: RoundedRectangle(cornerRadius: Radius.card))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint(LibraryCopy.returnToRecording)
        .accessibilityIdentifier("activeRecordingCard")
    }
}

/// "Transcribing <title>" with the percent, a 4 pt bar and line 2 (time left, a download, "· N more in queue"). A tap
/// opens the running note, or Settings for a download on its own. VoiceOver hears it when its stage changes and at
/// each 5 % step, not at every update.
struct ProgressBannerCard: View {
    let banner: ProgressBanner
    let open: () -> Void

    var body: some View {
        let title = LibraryCopy.progressTitle(banner)
        let line = LibraryCopy.progressLine(banner)
        let step = banner.announcement.step
        Button(action: open) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Spacer(minLength: 8)
                    if let percent = banner.percent { Text(ProgressText.percent(percent)).font(.subheadline.monospacedDigit()) }
                }
                if let fraction = banner.fraction {
                    GeometryReader { proxy in
                        Capsule().fill(Color.line)
                            .overlay(alignment: .leading) {
                                Capsule().fill(Color.progress).frame(width: proxy.size.width * min(1, max(0, fraction)))
                            }
                    }.frame(height: 4)
                }
                Text(line).font(.caption).foregroundStyle(Color.muted)
            }
            .foregroundStyle(Color.ink).padding(.horizontal, 16).padding(.vertical, 14)
            .background(Color.surface, in: RoundedRectangle(cornerRadius: Radius.control))
            .overlay { RoundedRectangle(cornerRadius: Radius.control).strokeBorder(Color.line) }
        }
        .buttonStyle(.plain)
        .accessibilityLabel([title, step.map(ProgressText.percent), line].compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint(banner.noteID == nil ? LibraryCopy.openSettings : LibraryCopy.openNote)
        .accessibilityAddTraits(.updatesFrequently)
        .accessibilityIdentifier("progressBanner")
        .onChange(of: banner.announcement) { _, _ in
            AccessibilityNotification.Announcement([title, step.map(ProgressText.percent), line].compactMap { $0 }
                .joined(separator: ", ")).post()
        }
    }
}

/// Import audio and Record, pinned to the bottom of the Library. While a recording runs, Record reads
/// "Recording · 24:07" and returns to it. When both do not fit side by side (a narrow window, large text), Import
/// collapses to a round icon (Android `CaptureBar`). When the library cannot be opened both are off, and say why.
struct CaptureBar: View {
    @Environment(RecordingStore.self) private var recording
    let unavailable: Bool
    var gutter: CGFloat = 14
    let importAudio: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 18) { importButton(collapsed: false); Spacer(minLength: 8); recordButton }
            HStack(spacing: 12) { importButton(collapsed: true); Spacer(minLength: 8); recordButton }
        }
        .disabled(unavailable)
        // Pinned over the list, the bar stops growing at xxxLarge and shows the Large Content Viewer instead.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge).accessibilityShowsLargeContentViewer()
        .padding(.horizontal, gutter).padding(.vertical, 14)
        .readableWidth()
        .captureBarBackground()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("captureBar")
    }

    private func importButton(collapsed: Bool) -> some View {
        Button(action: importAudio) {
            if collapsed {
                Image(systemName: "square.and.arrow.down")
                    .font(.title3.weight(.semibold)).foregroundStyle(Color.ink)
                    .frame(width: 52, height: 52)
                    .importButtonSurface(in: Circle())
            } else {
                Label(LibraryPhase1Copy.importAudio, systemImage: "square.and.arrow.down")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(Color.ink)
                    .fixedSize().padding(.horizontal, 16).frame(minWidth: 88, minHeight: 52)
                    .importButtonSurface(in: Capsule())
            }
        }
        .accessibilityLabel(LibraryPhase1Copy.importAudio)
        .accessibilityHint(unavailable ? LibraryCopy.unavailableTitle : BulkTransferCopy.filter)
        .accessibilityIdentifier("importButton")
    }

    private var recordButton: some View {
        let active = recording.state.activeRecording
        return Button { Task { await recording.start() } } label: {
            if let active {
                Label(LibraryCopy.recordingButton(TimeText.clock(active.elapsed)), systemImage: "waveform").monospacedDigit().fixedSize()
            } else {
                Label(LibraryPhase1Copy.record, systemImage: "mic.fill").fixedSize()
            }
        }
        .buttonStyle(RecordButtonStyle())
        .disabled(recording.isBusy)
        .accessibilityLabel(active == nil ? LibraryCopy.recordDescription : LibraryCopy.returnToRecording)
        .accessibilityHint(unavailable ? LibraryCopy.unavailableTitle : "")
        .accessibilityIdentifier("recordButton")
    }
}

private extension View {
    @ViewBuilder func captureBarBackground() -> some View {
        if #available(iOS 26.0, *) {
            self
        } else {
            background(Color.paper)
        }
    }

    @ViewBuilder func importButtonSurface<S: Shape>(in shape: S) -> some View {
        if #available(iOS 26.0, *) {
            glassEffect(.regular, in: shape)
        } else {
            background(Color.ink.opacity(0.1), in: shape)
        }
    }
}
