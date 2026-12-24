import SwiftUI
import ZirmetoEngine
import ZirmetoNotebook

/// The note's marked moments (`D116`), in a card in the normal text colour: each shows its time, speaker and
/// words on one line, seeks to its moment, and can be removed.
struct BookmarksSection: View {
    let note: Note
    var transcript: NoteTranscript = .empty
    @Binding var isExpanded: Bool
    let model: NoteScreenModel
    var canSeek = true
    var revealTurn: ((String) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                isExpanded.toggle()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "bookmark")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Color.ink)
                        .accessibilityHidden(true)
                    Text(NoteCopy.markedMoments(note.bookmarks.count))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Color.ink)
                    Spacer(minLength: 8)
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.muted)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 14)
                .frame(minHeight: HitTarget.minimum)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isButton)
            .accessibilityHint(MeetingPhase1Copy.markedMomentsToggleA11y)
            .accessibilityIdentifier("markedMomentsToggle")

            if isExpanded {
                Divider().overlay(Color.lineSoft).padding(.horizontal, 14)
                VStack(spacing: 0) {
                    ForEach(Array(note.bookmarks.enumerated()), id: \.element.id) { index, bookmark in
                        if index > 0 {
                            Divider().overlay(Color.lineSoft).padding(.horizontal, 14)
                        }
                        bookmarkRow(bookmark)
                    }
                }
            }
        }
        .cardBackground(radius: Radius.card)
        // Cards sit 14 pt from the screen edge inside the 24 pt reading gutter.
        .padding(.horizontal, -10)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("bookmarksSection")
    }

    private func bookmarkRow(_ bookmark: Bookmark) -> some View {
        let coveredTurnID = canSeek ? nil : transcript.turnID(covering: bookmark.time)
        let preview = (canSeek || coveredTurnID != nil) ? transcript.bookmarkPreview(at: bookmark.time) : nil
        let rowContent = HStack(spacing: 6) {
            Text(TimeText.clock(bookmark.time))
                .monospacedDigit()
                .foregroundStyle(Color.muted)
                .fixedSize()
            if let custom = bookmark.label, !custom.isEmpty {
                Text(custom)
                    .foregroundStyle(Color.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else if let preview {
                momentSummary(speaker: preview.speaker, words: preview.words)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 14)
        .padding(.vertical, 10)
        .frame(minHeight: HitTarget.minimum)
        .contentShape(Rectangle())
        return HStack(spacing: 4) {
            if canSeek {
                Button { model.seek(bookmark.time) } label: { rowContent }
                    .buttonStyle(.plain)
                    .accessibilityLabel(MeetingPhase1Copy.markedMomentSeekA11y(TimeText.clock(bookmark.time)))
                    .accessibilityValue(bookmarkAccessibilityValue(bookmark, preview: preview))
            } else if let turnID = coveredTurnID, let revealTurn {
                Button { revealTurn(turnID) } label: { rowContent }
                    .buttonStyle(.plain)
                    .accessibilityLabel(TimeText.clock(bookmark.time))
                    .accessibilityValue(bookmarkAccessibilityValue(bookmark, preview: preview))
            } else {
                rowContent
                    .accessibilityElement(children: .combine)
            }

            Button(NoteCopy.removeBookmark, systemImage: "minus.circle") {
                model.removeBookmark(bookmark.id)
            }
            .labelStyle(.iconOnly)
            .foregroundStyle(Color.muted)
            .frame(minWidth: HitTarget.minimum, minHeight: HitTarget.minimum)
            .padding(.trailing, 4)
        }
        .font(.subheadline)
    }

    private func momentSummary(speaker: SpeakerName?, words: String) -> Text {
        if let speaker {
            return Text(NoteCopy.speakerName(speaker)).fontWeight(.medium).foregroundStyle(Color.ink)
                + Text(verbatim: " ")
                + Text(words).foregroundStyle(Color.muted)
        }
        return Text(words).foregroundStyle(Color.ink)
    }

    private func bookmarkAccessibilityValue(_ bookmark: Bookmark, preview: (speaker: SpeakerName?, words: String)?) -> String {
        if let custom = bookmark.label, !custom.isEmpty { return custom }
        guard let preview else { return "" }
        if let speaker = preview.speaker {
            return "\(NoteCopy.speakerName(speaker)) \(preview.words)"
        }
        return preview.words
    }
}
