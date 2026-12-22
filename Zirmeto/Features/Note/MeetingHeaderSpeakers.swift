import SwiftUI
import ZirmetoNotebook

/// Names use the transcript's presentation, including speakers whose words only occur in inline replies.
struct MeetingHeaderSpeakers: View {
    let speakers: [TranscriptSpeaker]
    var renamable = true
    let nameSpeaker: (String) -> Void
    var openSpeakers: (() -> Void)? = nil
    @Environment(\.dynamicTypeSize) private var dynamicType

    var body: some View {
        if dynamicType.isAccessibilitySize, renamable, let openSpeakers, speakers.contains(where: { $0.id != NoteTranscripts.draftOneVoice }) {
            Button(action: openSpeakers) {
                HStack(spacing: 4) {
                    Text(NoteCopy.speakerCount(speakers.count))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Color.ink)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.muted)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: HitTarget.minimum, alignment: .leading)
                .contentShape(Rectangle())
                .padding(.vertical, -8)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("headerSpeakersCollapsed")
        } else {
            FlowLayout(spacing: 16, rowSpacing: 6) {
                ForEach(speakers, id: \.byteID) { speaker in
                    if !renamable || speaker.id == NoteTranscripts.draftOneVoice {
                        label(speaker)
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("headerSpeaker-\(speaker.id)")
                    } else {
                        Button { nameSpeaker(speaker.id) } label: { label(speaker) }
                            .buttonStyle(.plain)
                            .accessibilityElement(children: .combine)
                            .accessibilityHint(NoteCopy.nameThisSpeaker)
                            .accessibilityIdentifier("headerSpeaker-\(speaker.id)")
                    }
                }
            }
        }
    }

    private func label(_ speaker: TranscriptSpeaker) -> some View {
        HStack(spacing: 6) {
            Circle().fill(speaker.tint.color).frame(width: 7, height: 7).accessibilityHidden(true)
            Text(NoteCopy.speakerName(speaker.name)).font(.subheadline).foregroundStyle(speaker.tint.color)
                .underline(!speaker.name.isNamed, color: Color.muted.opacity(0.55))
                .fixedSize(horizontal: false, vertical: true)
            if speaker.auto {
                AutoSpeakerChip()
            }
        }
        .frame(minHeight: HitTarget.minimum, alignment: .leading)
        .contentShape(Rectangle())
        .padding(.vertical, -11)
    }
}

/// The "auto" pill beside an automatically named speaker, shared by the meeting header and each turn.
struct AutoSpeakerChip: View {
    var body: some View {
        Text(NoteCopy.auto)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(Color.muted)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .overlay(Capsule().stroke(Color.muted.opacity(0.5), lineWidth: 1))
    }
}
