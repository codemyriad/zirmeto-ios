import Foundation
import Observation
import ZirmetoNotebook

/// The end of a recording: the note sealed with its title and duration, then its audio compressed and handed to
/// transcription.
///
/// Touches: `policy`, `titleWrite` and `captureURL` (ended and cleared), `compressions`; the state only through
/// `setState`, `setFinalizing` and `endActivity`.
extension RecordingController {
    func end(_ stop: Stop, title: String?, recording admitted: ActiveRecording? = nil) async {
        let current: ActiveRecording
        if let admitted {
            // A start may publish its active capture before its position-zero write fails. That failed start
            // already stopped/discarded the capture; its queued Finish must not seal or stop it a second time.
            guard state == .finishing(noteID: admitted.noteID) else { return }
            current = admitted
        } else {
            guard let active = state.activeRecording else { return }
            current = active
            setState(.finishing(noteID: current.noteID))
        }
        policy?.cancel(); policy = nil
        titleWrite?.cancel(); await titleWrite?.value; titleWrite = nil
        let id = current.noteID
        let elapsed = parts.capture.elapsed
        let duration = (try? await parts.capture.stop().duration) ?? elapsed
        let url = captureURL
        captureURL = nil
        endActivity()
        await parts.precompute?.stop(noteID: id)

        guard let url, Self.hasAudio(at: url) else {
            finishingTitle = nil
            try? await parts.notes.discard(id)
            setState(.ended(noteID: nil, outcome: .microphoneFailed))
            return
        }
        let tooLong = duration > Limits.maxTranscribeDuration
        let after = stop == .user ? await next(tooLong: tooLong) : .audioOnly
        let editedWhileFinishing = finishingTitle?.noteID == id ? finishingTitle?.title : nil
        finishingTitle = nil
        let finalTitle = NoteTitles.clean(editedWhileFinishing ?? title ?? current.title) ?? current.defaultTitle
        // Marked queued at once: a kill before the hand-off leaves the note interrupted, not silently audio only.
        let status: NoteStatus = after == .transcribe ? .queued : .audioOnly
        let seal: @Sendable (inout Note) -> Void = { note in
            if !(note.titleSource == .user && finalTitle == current.defaultTitle) {
                note.setRecordingTitle(finalTitle, defaultTitle: current.defaultTitle)
            }
            note.duration = duration; note.audio = .plain; note.status = status
            if tooLong { note.failure = .long }
        }
        let sealed = (try? await parts.notes.update(id, seal)) ?? nil
        if sealed == nil || after != .transcribe {
            parts.precompute?.discardPrecomputedSpans(for: id)
        }
        if sealed == nil {
            // Stays live on disk until the next launch's recovery; on screen it is a plain note now.
            await parts.notes.showUnsaved(id) { seal(&$0); $0.status = .audioOnly }
        }
        let outcome: RecordingOutcome = switch stop {
        case .user: .saved(sealed == nil ? .audioOnly : after)
        case .space: .stoppedForSpace
        case .microphone: .microphoneFailed
        }
        if sealed != nil { compress(id, url, thenTranscribe: after == .transcribe) }
        setState(.ended(noteID: id, outcome: outcome))
        if stop != .user, !isAppActive, let notifier = parts.notifier {
            let notification = ResultNotification(noteID: id, title: finalTitle,
                                                  kind: stop == .space ? .recordingStopped : .microphoneFailed)
            Task { await notifier.post(notification) }
        }
    }

    /// After a saved recording: transcription with consent (recorded, or nothing to download), else the consent
    /// question or audio only. A recording longer than one transcription takes stays audio only, as does every one
    /// while automatic transcription is off or `transcriptionMode` is `.recordOnly`.
    func next(tooLong: Bool) async -> AfterFinish {
        let settings = parts.settings
        guard !tooLong, settings.autoTranscribe, settings.transcriptionMode.autoEnqueueOnStop else { return .audioOnly }
        guard await parts.consent.unavailability(.transcribe, settings.speechLanguage) == nil else { return .audioOnly }
        if await parts.consent.allows(.transcribe, settings.speechLanguage) { return .transcribe }
        return settings.modelsDeclinedAt != nil ? .audioOnly : .askConsent
    }

    /// Reads the waveform, compresses the capture to M4A (unless a precompute checkpoint will resume from the finalized
    /// CAF) and hands the note to transcription.
    func compress(_ id: UUID, _ capture: URL, thenTranscribe transcribe: Bool) {
        setFinalizing(id, true)
        parts.handoff.audioFinalizing(id)
        let preserveCAFForResume = transcribe && (parts.precompute?.hasPrecomputeCheckpoint(for: id) ?? false)
        if transcribe && !preserveCAFForResume { parts.precompute?.discardPrecomputedSpans(for: id) }
        compressions[id] = Task { [weak self] in
            guard let self else { return }
            defer { compressions[id] = nil } // Last, so `settle()` waits for the hand-off too.
            let readable = await finishAudio(id, capture, preserveCAF: preserveCAFForResume)
            setFinalizing(id, false)
            parts.handoff.audioReady(id)
            // Cancelled while compressing ("Waiting to transcribe" shows Cancel): the user's choice stands.
            guard transcribe else { return }
            guard await parts.notes.note(id)?.status == .queued else {
                parts.precompute?.discardPrecomputedSpans(for: id)
                return
            }
            let queued = readable ? await parts.handoff.handOff(id) : false
            if !queued {
                parts.precompute?.discardPrecomputedSpans(for: id)
                _ = try? await parts.notes.update(id) { if $0.status == .queued { $0.status = .audioOnly } }
            }
        }
    }

    /// False when the capture cannot be read; its note then shows that the audio could not be read.
    func finishAudio(_ id: UUID, _ capture: URL, preserveCAF: Bool = false) async -> Bool {
        let notes = parts.notes
        guard let summary = try? await parts.audio.inspect(capture) else {
            _ = try? await notes.update(id) { $0.failure = .audio }
            return false
        }
        _ = try? await notes.update(id) { $0.duration = summary.duration; $0.waveform = summary.waveform }
        if preserveCAF { return true }
        let compressed = capture.deletingLastPathComponent().appendingPathComponent(Self.compressedFilename)
        do {
            try await parts.audio.compress(capture, to: compressed)
            // AAC export can move the endpoint across a whole second. Publish the replacement and its
            // playback duration together, only once it is readable; any failure keeps the original CAF.
            let stored = try await parts.audio.inspect(compressed)
            if try await notes.update(id, {
                $0.audioFilename = Self.compressedFilename
                $0.duration = stored.duration
            }) != nil {
                try? FileManager.default.removeItem(at: capture)
            } else {
                try? FileManager.default.removeItem(at: compressed)
            }
        } catch {
            try? FileManager.default.removeItem(at: compressed)
            onCompressionFailed?(id)
        }
        return true
    }
}
