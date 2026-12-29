import Foundation

/// Recording and write-down metadata persisted alongside a note (`recordingDetails.writingDown.recognitionProfile`).
public struct RecordingDetails: Codable, Hashable, Sendable {
    public struct WritingDown: Codable, Hashable, Sendable {
        public var recognitionProfile: String?
        public init(recognitionProfile: String? = nil) {
            self.recognitionProfile = recognitionProfile
        }
    }

    public var writingDown: WritingDown?
    public init(writingDown: WritingDown? = nil) {
        self.writingDown = writingDown
    }
}

/// One recording or import with everything shown about it. Stored as `note.json`, schema 2; schema 1 files decode and
/// are written back as schema 2 on their next save.
public struct Note: Identifiable, Hashable, Sendable {
    public static let schemaVersion = 2

    public var id: UUID
    public var title: String
    /// Who `title` belongs to. A note without it (an earlier build's, or one made without saying) keeps its title as
    /// the person's, so nothing generated ever replaces it.
    public var titleSource: NoteTitleSource = .user
    /// How a `.meetingWindow` title was generated; nil for the dated default and for the person's titles.
    public var titleGeneration: NoteTitleGeneration?
    /// Catalogue fallback only; never display this as an imported meeting start.
    public var createdAt: Date
    public var meetingTime: MeetingTime
    /// D112 (L-87): RFC 3339 timestamp with explicit UTC offset when the person set the date and time.
    public var userStartedAt: String?
    /// Last-modified time of an imported source file, used only to prefill Set date and time; never displayed as the meeting date.
    public var sourceModifiedAt: Date?
    public var sortDate: Date { meetingTime.instant ?? createdAt }
    public var audioFilename: String
    public var duration: Double = 0
    public var status: NoteStatus = .audioOnly
    public var transcript: [TranscriptSegment] = []
    public var bookmarks: [Bookmark] = []
    /// Whether portable marked moments (`D116`) from an imported Zirmeto document have been hydrated into `bookmarks`.
    /// False only for pre-D116 `note.json` files of imported documents until `NoteRepository.load()` migrates them.
    public var portableMomentsSynced = true
    public var waveform: [Float] = []
    public var isFavorite = false
    public var trashedAt: Date?
    public var playbackPosition: Double = 0
    /// The language of the shown transcript as the run that made its words wrote it (`TranscriptLanguage`): a BCP-47
    /// tag such as `it-IT`, `und` for a recognizer that does not say, an imported variant's value as stored, or empty
    /// without words. Each kept version holds its own; selecting one brings its language back.
    public var language = ""
    public var audio: AudioState = .plain
    public var origin: NoteOrigin = .recorded
    public var document: DocumentInfo?
    public var sourceSha256: String?
    public var trashedJob: TrashedJob?
    /// The Library preview, cached at the last playback position.
    public var previewText: String?
    public var failure: JobFailure?
    public var speakerAnalysisFailure: JobFailure?
    /// Why another recognizer than the job's own took the note's transcription (`MEMORY` or `MODEL`: Parakeet Ultra
    /// could not run, so Whistle did). Set when the job is handed over and kept with the transcript that run makes;
    /// gone when that run fails or the person starts another transcription.
    public var fallbackFailure: JobFailure?
    public var originalAudioFilename: String?
    public var speakers: [NoteSpeaker]?
    public var versions: [TranscriptVersion]?
    public var selectedVersionID: UUID?
    public var recordingDetails: RecordingDetails?
    /// Optional verified local LLM summary with provenance and transcript digest (D123).
    public var summary: NoteSummary?

    public init(id: UUID = UUID(), title: String, createdAt: Date = Date(), audioFilename: String = "audio.m4a") {
        self.id = id; self.title = title; self.createdAt = createdAt; self.audioFilename = audioFilename
        self.meetingTime = .instant(createdAt)
    }

    /// Stored words and versions come from completed runs; in-progress checkpoints belong to the job.
    /// Ready also records a completed run that found no speech.
    public var hasFinishedTranscript: Bool {
        status == .ready || !transcript.isEmpty || versions?.isEmpty == false
    }

    public var text: String { transcript.map(\.text).joined(separator: " ") }
    public var wordCount: Int { text.split(whereSeparator: \.isWhitespace).count }
    public var isRecording: Bool { audio == .live }

    #if DEBUG
    /// Hears the id of each note decoded by the task that sets it, so a test can count a launch's decodes.
    @TaskLocal public static var onDecode: (@Sendable (UUID) -> Void)?
    #endif
}

public enum NoteDecodingError: Error, Equatable {
    case unsupportedSchema(Int)
}

extension Note: Codable {
    private enum CodingKeys: String, CodingKey {
        case schemaVersion, id, title, titleSource, titleGeneration, createdAt, meetingTime, userStartedAt, sourceModifiedAt, audioFilename, duration, status, transcript, bookmarks, portableMomentsSynced, waveform
        case isFavorite, trashedAt, playbackPosition, language, audio, origin, document, sourceSha256, trashedJob
        case previewText, failure, speakerAnalysisFailure, fallbackFailure, originalAudioFilename, speakers, versions, selectedVersionID, recordingDetails, summary
        // Schema 1 only.
        case failureMessage, playbackUnavailable, speakerAnalysisMessage
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let schema = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        guard (1...Self.schemaVersion).contains(schema) else { throw NoteDecodingError.unsupportedSchema(schema) }
        id = try c.decode(UUID.self, forKey: .id)
        #if DEBUG
        Self.onDecode?(id)
        #endif
        title = try c.decode(String.self, forKey: .title)
        // Missing or unknown provenance protects the title.
        titleSource = (try? c.decodeIfPresent(NoteTitleSource.self, forKey: .titleSource)) ?? .user
        if titleSource == .meetingWindow {
            titleGeneration = try? c.decodeIfPresent(NoteTitleGeneration.self, forKey: .titleGeneration)
        }
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        meetingTime = try c.decodeIfPresent(MeetingTime.self, forKey: .meetingTime) ?? .unknown
        userStartedAt = try c.decodeIfPresent(String.self, forKey: .userStartedAt)
        sourceModifiedAt = try c.decodeIfPresent(Date.self, forKey: .sourceModifiedAt)
        audioFilename = try c.decode(String.self, forKey: .audioFilename)
        duration = try c.decodeIfPresent(Double.self, forKey: .duration) ?? 0
        status = (try? c.decodeIfPresent(NoteStatus.self, forKey: .status)) ?? .audioOnly
        transcript = try c.decodeIfPresent([TranscriptSegment].self, forKey: .transcript) ?? []
        bookmarks = try c.decodeIfPresent([Bookmark].self, forKey: .bookmarks) ?? []
        waveform = try c.decodeIfPresent([Float].self, forKey: .waveform) ?? []
        isFavorite = try c.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
        trashedAt = try c.decodeIfPresent(Date.self, forKey: .trashedAt)
        playbackPosition = try c.decodeIfPresent(Double.self, forKey: .playbackPosition) ?? 0
        language = try c.decodeIfPresent(String.self, forKey: .language) ?? ""
        originalAudioFilename = try c.decodeIfPresent(String.self, forKey: .originalAudioFilename)
        speakers = try c.decodeIfPresent([NoteSpeaker].self, forKey: .speakers)
        versions = try c.decodeIfPresent([TranscriptVersion].self, forKey: .versions)
        selectedVersionID = try c.decodeIfPresent(UUID.self, forKey: .selectedVersionID)
        recordingDetails = try c.decodeIfPresent(RecordingDetails.self, forKey: .recordingDetails)
        summary = try? c.decodeIfPresent(NoteSummary.self, forKey: .summary)
        document = try c.decodeIfPresent(DocumentInfo.self, forKey: .document)
        sourceSha256 = try c.decodeIfPresent(String.self, forKey: .sourceSha256)
        trashedJob = try c.decodeIfPresent(TrashedJob.self, forKey: .trashedJob)
        previewText = try c.decodeIfPresent(String.self, forKey: .previewText)
        fallbackFailure = try c.decodeIfPresent(JobFailure.self, forKey: .fallbackFailure)
        if schema == 1 {
            try decodeSchemaOne(c)
        } else {
            audio = try c.decode(AudioState.self, forKey: .audio)
            origin = try c.decode(NoteOrigin.self, forKey: .origin)
            failure = try c.decodeIfPresent(JobFailure.self, forKey: .failure)
            speakerAnalysisFailure = try c.decodeIfPresent(JobFailure.self, forKey: .speakerAnalysisFailure)
        }
        if let synced = try c.decodeIfPresent(Bool.self, forKey: .portableMomentsSynced) {
            portableMomentsSynced = synced
        } else {
            portableMomentsSynced = (origin != .importedDocument)
        }
        // Before D95 the recorder persisted its admission/start stamp in createdAt and never
        // changed it at finish or compression. An explicit schema-2 recorded origin identifies
        // that stamp; imports and recovery use their import/seal/filesystem times instead.
        // Schema 1 had no origin and imported M4A also used audio.m4a, so only its recorder-only
        // capture.caf filename is evidence. Do not replace an explicit unknown/new-format value.
        if !c.contains(.meetingTime), origin == .recorded, status != .recording, audio != .live,
           document == nil, sourceSha256 == nil, originalAudioFilename == nil,
           versions?.contains(where: { $0.portableID != nil }) != true,
           schema >= 2 || audioFilename == "capture.caf" {
            meetingTime = .instant(createdAt)
        }
        backfillSpeakerColours()
    }

    private mutating func decodeSchemaOne(_ c: KeyedDecodingContainer<CodingKeys>) throws {
        if try c.decodeIfPresent(String.self, forKey: .playbackUnavailable) != nil {
            audio = .unplayable(.unsupportedFormat)
        } else {
            audio = status == .recording ? .live : .plain
        }
        if versions?.contains(where: { $0.portableID != nil }) == true {
            origin = .importedDocument
        } else if originalAudioFilename != nil {
            origin = .imported
        }
        failure = try c.decodeIfPresent(String.self, forKey: .failureMessage).map(Self.legacyFailure)
        speakerAnalysisFailure = try c.decodeIfPresent(String.self, forKey: .speakerAnalysisMessage)
            .map { $0.hasPrefix("No speakers were detected") ? .empty : .speakers }
        migrateSpeakers()
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Self.schemaVersion, forKey: .schemaVersion)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encode(titleSource, forKey: .titleSource)
        try c.encodeIfPresent(titleGeneration, forKey: .titleGeneration)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(meetingTime, forKey: .meetingTime)
        try c.encodeIfPresent(userStartedAt, forKey: .userStartedAt)
        try c.encodeIfPresent(sourceModifiedAt, forKey: .sourceModifiedAt)
        try c.encode(audioFilename, forKey: .audioFilename)
        try c.encode(duration, forKey: .duration)
        try c.encode(status, forKey: .status)
        try c.encode(transcript, forKey: .transcript)
        try c.encode(bookmarks, forKey: .bookmarks)
        try c.encode(portableMomentsSynced, forKey: .portableMomentsSynced)
        try c.encode(waveform, forKey: .waveform)
        try c.encode(isFavorite, forKey: .isFavorite)
        try c.encodeIfPresent(trashedAt, forKey: .trashedAt)
        try c.encode(playbackPosition, forKey: .playbackPosition)
        try c.encode(language, forKey: .language)
        try c.encode(audio, forKey: .audio)
        try c.encode(origin, forKey: .origin)
        try c.encodeIfPresent(document, forKey: .document)
        try c.encodeIfPresent(sourceSha256, forKey: .sourceSha256)
        try c.encodeIfPresent(trashedJob, forKey: .trashedJob)
        try c.encodeIfPresent(previewText, forKey: .previewText)
        try c.encodeIfPresent(failure, forKey: .failure)
        try c.encodeIfPresent(speakerAnalysisFailure, forKey: .speakerAnalysisFailure)
        try c.encodeIfPresent(fallbackFailure, forKey: .fallbackFailure)
        try c.encodeIfPresent(originalAudioFilename, forKey: .originalAudioFilename)
        try c.encodeIfPresent(speakers, forKey: .speakers)
        try c.encodeIfPresent(versions, forKey: .versions)
        try c.encodeIfPresent(selectedVersionID, forKey: .selectedVersionID)
        try c.encodeIfPresent(recordingDetails, forKey: .recordingDetails)
        try c.encodeIfPresent(summary, forKey: .summary)
    }

    /// Schema 1 stored the failure as English text; the messages Zirmeto wrote map to their codes.
    static func legacyFailure(_ message: String) -> JobFailure {
        if message.hasPrefix("Transcription was interrupted") || message.hasPrefix("Transcription paused when iOS") { return .interrupted }
        if message.hasPrefix("This recording was interrupted") { return .audio }
        return .unknown
    }
}
