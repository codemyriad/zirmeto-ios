import AVFoundation
import ZirmetoEngine
import ZirmetoNotebook
import Foundation
import Synchronization

/// Hears the speakers of a growing recording behind Cohere's words, one window at a time: the windows, samples and
/// turn policy of `SpeakerAnalyzer`'s whole-file pass, so that pass can go on from the last window (`RecordedSpeakers`).
/// Only full windows are heard. What is left at Stop belongs to the pass after it.
///
/// `CAFPrefixPrecomputer` calls it when the words have caught up, and only it decides whether the device allows a
/// window. A follower made later for the same recording reads the audio from the start again, without the model, to
/// bring the resampler to the same place and to compare the samples of every window already heard.
///
/// One caller awaits each call before the next. All reads finish before the reader goes back to the words. Only
/// the diarizer's work on a copied window can still be running, on the speaker thread. Closing joins it there.
final class RecordingSpeakerFollower: @unchecked Sendable {
    enum Step: Sendable {
        /// No full window is there yet, or it may not be heard now.
        case waiting
        /// One window was heard, or known from before.
        case advanced
        /// The diarizer or the audio failed. What was saved stays valid.
        case failed
    }

    /// Each automatic save includes every earlier window. After 400 windows save
    /// each additional 1% so that doubling a long recording need not quadruple the
    /// history written. Pausing or stopping always flushes the remaining work.
    static func shouldSave(windows: Int, unsaved: Int) -> Bool {
        unsaved >= max(4, (windows + 99) / 100)
    }

    private let engines: any SpeakerEngines
    private let fileURL: URL
    private let input: AVAudioFormat
    private let blockFrames: UInt64
    private var converter: AVAudioConverter?
    private var begun = false
    private var cursor: UInt64 = 0
    /// The 16 kHz samples from the start of the next window on.
    private var samples: [Float] = []
    /// What an earlier follower heard, until its windows are passed.
    private var earlier: RecordedSpeakers?
    private var windows: [RecordedSpeakers.Window] = []
    private var unsaved = 0
    private var diarizer: (any StreamingDiarizer)?

    init?(engines: any SpeakerEngines, fileURL: URL, sampleRate: Int) {
        guard let input = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate), channels: 1,
                                        interleaved: false) else { return nil }
        self.engines = engines; self.fileURL = fileURL; self.input = input
        blockFrames = UInt64(AppleSpeechWindows.samples(AppleSpeechWindows.blockMs, sampleRate: sampleRate))
    }

    private enum Work: Sendable {
        case idle
        case hearing
        case done(Step)
    }

    private let work = Mutex<Work>(.idle)

    /// Only read the diarizer off its thread between calls with no work outstanding.
    var isOpen: Bool {
        if case .idle = work.withLock({ $0 }) { return diarizer != nil }
        return true
    }

    /// Takes the next window of the audio before `safe`. `mayHear` is asked right before the diarizer loads (false) and
    /// before it hears a window (true); the window waits while it says no.
    /// With `wake`, return the reader as soon as the window is ready and signal when its result can be collected.
    func step(_ reader: LiveCAFReader, through safe: UInt64, cancel: CancelFlag, wake: WakeSignal? = nil,
              mayHear: @escaping @Sendable (_ open: Bool) -> Bool) async -> Step {
        let result = work.withLock { state -> Step? in
            switch state {
            case .idle: return nil
            case .hearing: return .waiting
            case .done(let answer):
                state = .idle
                return answer
            }
        }
        if let result { return result }
        let step = try? await InferenceThread.speakers.run { [self] () -> Step in
            do { return try next(reader, safe, cancel, wake, mayHear) } catch is CancellationError { return .waiting } catch {
                // Its cache may hold half a window.
                diarizer = nil
                return .failed
            }
        }
        return step ?? .failed
    }

    /// Queued after the window, even on cancellation. The native budget stays held through this call.
    func close() async {
        _ = try? await InferenceThread.speakers.run { [self] in
            save()
            diarizer = nil
            work.withLock { $0 = .idle }
        }
    }

    private func next(_ reader: LiveCAFReader, _ safe: UInt64, _ cancel: CancelFlag,
                      _ wake: WakeSignal?, _ mayHear: @escaping @Sendable (Bool) -> Bool) throws -> Step {
        if !begun {
            begun = true
            earlier = RecordedSpeakers.load(from: fileURL)
            startOver()
        }
        let windowSamples = SpeakerBudget.fileWindowSamples
        while samples.count < windowSamples {
            guard cursor + blockFrames <= safe else { return .waiting }
            try cancel.check()
            let block = try reader.readFloats(fromFrame: cursor, frameCount: blockFrames)
            if let converter {
                guard let converted = CAFPrefixPrecomputer.convertBlock(
                    block, sourceFormat: input, outputFormat: SpeakerAnalyzer.format, converter: converter
                ) else { throw JobFailure.audio }
                samples += converted
            } else {
                samples += block
            }
            cursor += blockFrames
        }
        let audio = PcmAudio(Array(samples.prefix(windowSamples)), sampleRate: Limits.asrRate)
        let sha = CohereFinal.pcmSHA256(audio.samples)
        if let earlier, windows.count < earlier.windows.count {
            guard earlier.windows[windows.count].pcmSha256 == sha else {
                // Of other audio: hear this recording from its start.
                self.earlier = nil
                startOver()
                return .advanced
            }
            pass(earlier.windows[windows.count])
            return .advanced
        }
        if !isOpen {
            guard !cancel.isSet, mayHear(false) else { return .waiting }
            self.diarizer = try engines.openDiarizer(restored: earlier?.state)
            earlier = nil
        }
        // Asked after the load too: it takes a while, and Stop waits for the window.
        guard !cancel.isSet, mayHear(true) else { return .waiting }
        guard let wake else { return try hear(audio, sha: sha) }
        work.withLock { $0 = .hearing }
        InferenceThread.speakers.enqueue { [self] in
            let result: Step
            do {
                if cancel.isSet || !mayHear(true) {
                    result = .waiting
                } else {
                    result = try hear(audio, sha: sha)
                }
            } catch {
                // A failed call can leave a partly updated model. Never save its state.
                diarizer = nil
                result = .failed
            }
            work.withLock { $0 = .done(result) }
            wake.signal()
        }
        return .waiting
    }

    private func hear(_ audio: PcmAudio, sha: String) throws -> Step {
        guard let diarizer else { throw JobFailure.model }
        let windowSamples = SpeakerBudget.fileWindowSamples
        let start = Int64(windows.count) * Int64(windowSamples - IncrementalTranscript.overlapSamples)
        let turns = try diarizer.process(audio, startMs: start * 1000 / Int64(Limits.asrRate))
        pass(RecordedSpeakers.Window(pcmSha256: sha, turns: turns))
        unsaved += 1
        if Self.shouldSave(windows: windows.count, unsaved: unsaved) { save() }
        return .advanced
    }

    private func pass(_ window: RecordedSpeakers.Window) {
        windows.append(window)
        samples.removeFirst(SpeakerBudget.fileWindowSamples - IncrementalTranscript.overlapSamples)
    }

    private func startOver() {
        cursor = 0
        samples = []
        windows = []
        converter = input == SpeakerAnalyzer.format ? nil : AVAudioConverter(from: input, to: SpeakerAnalyzer.format)
        converter?.downmix = true
    }

    /// Best effort: without the file the pass after Stop hears the whole recording.
    private func save() {
        guard unsaved > 0, let diarizer else { return }
        unsaved = 0
        try? RecordedSpeakers(windows: windows, state: diarizer.state).save(to: fileURL)
    }
}
