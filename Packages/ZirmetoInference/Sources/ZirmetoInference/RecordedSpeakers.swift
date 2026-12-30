import ZirmetoCore
import ZirmetoEngine
import ZirmetoNotebook
import Foundation

/// The speakers heard while a recording was made (`work/recorded-speakers.plist`): the turns of every finished window
/// of `SpeakerAnalyzer`'s whole-file pass, and the diarizer's state after the last of them. Each window is tied to its
/// exact 16 kHz samples, so the file is only ever used for the audio that was heard. `RecordingSpeakerFollower` writes
/// it, and `SpeakerAnalyzer` goes on from it after Stop.
struct RecordedSpeakers: Codable, Hashable, Sendable {
    /// Raise it when the resampling, the turn policy, the diarizer's settings or the native runtime change. The model
    /// and the windows' length are compared by themselves.
    static let currentVersion = 1
    static let filename = "recorded-speakers.plist"
    static let maximumBytes = 8 << 20

    struct Window: Codable, Hashable, Sendable {
        /// `CohereFinal.pcmSHA256` of the window's samples.
        let pcmSha256: String
        /// Its turns on its own clock: start, end and slot of each, one after the other.
        private let values: [Int64]
        var turns: [DiarizerTurn] { RecordedSpeakers.turns(values) }

        init(pcmSha256: String, turns: [DiarizerTurn]) {
            self.pcmSha256 = pcmSha256
            values = RecordedSpeakers.values(turns)
        }
    }

    let version: Int
    let model: String
    let windowSamples: Int
    let overlapSamples: Int
    let windows: [Window]
    private let cache: Data
    private let elapsedMs: Int64
    private let shown: [Int64]
    private let standard: [Int64]?
    private let includingReplies: [Int64]?

    init(windows: [Window], state: DiarizerState, version: Int = currentVersion,
         model: String = ModelCatalog.diarizationModel.sha256) {
        self.version = version; self.model = model; self.windows = windows
        windowSamples = SpeakerBudget.fileWindowSamples
        overlapSamples = IncrementalTranscript.overlapSamples
        cache = DiarizerState.bytes(state.cache)
        elapsedMs = state.elapsedMs
        shown = Self.values(state.turns)
        standard = state.shortReplies.map { Self.values($0.standard) }
        includingReplies = state.shortReplies.map { Self.values($0.includingReplies) }
    }

    /// The diarizer's state after the last window.
    var state: DiarizerState {
        var replies: DiarizerState.ShortReplies?
        if let standard, let includingReplies {
            replies = .init(standard: Self.turns(standard), includingReplies: Self.turns(includingReplies))
        }
        return DiarizerState(cache: DiarizerState.floats(cache) ?? [], elapsedMs: elapsedMs, turns: Self.turns(shown),
                             shortReplies: replies)
    }

    static func defaultURL(forAudioURL audioURL: URL) -> URL {
        audioURL.deletingLastPathComponent()
            .appendingPathComponent(CheckpointFiles.directoryName, isDirectory: true)
            .appendingPathComponent(filename)
    }

    /// The file at `url`; nil when there is none, it cannot be read, or another version or model wrote it.
    static func load(from url: URL) -> RecordedSpeakers? {
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, (1...maximumBytes).contains(size),
              let data = try? Data(contentsOf: url),
              let recorded = try? PropertyListDecoder().decode(RecordedSpeakers.self, from: data),
              recorded.version == currentVersion, recorded.model == ModelCatalog.diarizationModel.sha256,
              recorded.windowSamples == SpeakerBudget.fileWindowSamples,
              recorded.overlapSamples == IncrementalTranscript.overlapSamples, !recorded.windows.isEmpty,
              recorded.cache.count.isMultiple(of: 4), recorded.cache.count / 4 <= SpeakerBudget.diarizerStateFloats else {
            return nil
        }
        return recorded
    }

    /// Replaces the file at `url`. Creates only the `work/` folder, as `CheckpointFiles.save` does.
    func save(to url: URL) throws {
        let folder = url.deletingLastPathComponent(), fm = FileManager.default
        let protection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        if !fm.fileExists(atPath: folder.path) {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: protection)
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(self)
        guard data.count <= Self.maximumBytes else { throw CocoaError(.fileWriteUnknown) }
        let temporary = folder.appendingPathComponent(url.lastPathComponent + DurableFile.temporarySuffix)
        try DurableFile.writeSynced(data, to: temporary)
        try? fm.setAttributes(protection, ofItemAtPath: temporary.path)
        try DurableFile.rename(temporary, to: url)
        DurableFile.syncDirectory(folder)
    }

    private static func values(_ turns: [DiarizerTurn]) -> [Int64] {
        turns.flatMap { [$0.startMs, $0.endMs, Int64($0.speaker)] }
    }

    private static func turns(_ values: [Int64]) -> [DiarizerTurn] {
        stride(from: 0, to: values.count - values.count % 3, by: 3).map {
            DiarizerTurn(values[$0], values[$0 + 1], Int(values[$0 + 2]))
        }
    }
}

/// A diarizer that has heard the first windows already. For those it only compares the samples and gives the saved
/// turns; the first new window opens the native diarizer from the saved state. Other samples throw: the caller then
/// hears the whole file.
final class ResumedDiarizer: StreamingDiarizer {
    private let recorded: RecordedSpeakers
    private let open: (DiarizerState) throws -> any StreamingDiarizer
    private var next = 0
    private var diarizer: (any StreamingDiarizer)?

    init(_ recorded: RecordedSpeakers, open: @escaping (DiarizerState) throws -> any StreamingDiarizer) {
        self.recorded = recorded; self.open = open
    }

    var turns: [DiarizerTurn] { diarizer?.turns ?? recorded.state.turns }
    var elapsedMs: Int64 { diarizer?.elapsedMs ?? recorded.state.elapsedMs }
    var state: DiarizerState { diarizer?.state ?? recorded.state }

    func process(_ audio: PcmAudio, startMs: Int64) throws -> [DiarizerTurn] {
        if next < recorded.windows.count {
            let window = recorded.windows[next]
            guard CohereFinal.pcmSHA256(audio.samples) == window.pcmSha256 else { throw JobFailure.speakers }
            next += 1
            return window.turns
        }
        let diarizer = try self.diarizer ?? open(recorded.state)
        self.diarizer = diarizer
        return try diarizer.process(audio, startMs: startMs)
    }
}
