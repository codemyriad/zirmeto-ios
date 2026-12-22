import Foundation
import Observation
import ZirmetoNotebook

/// The Library (Android `LibraryViewModel`, features.md section 1): its rows built from the notes, the queue and the
/// recorder; the search, run 150 ms after the last keystroke (an empty query at once); the actions menu of each row
/// and its confirmations; and where its rows, inline actions and progress banner lead.
///
/// The notes are indexed when they change (observed through `Ports.notes`), not when the view reads `content`, so
/// reading it has no side effects.
@MainActor @Observable
public final class LibraryScreenModel {
    public struct Ports {
        /// Every note, newest first, Recently Deleted included. Observed: the index follows its changes.
        public var notes: @MainActor () -> [Note]
        /// The notes have not been read yet.
        public var loading: @MainActor () -> Bool
        /// The library could not be opened.
        public var unavailable: @MainActor () -> Bool
        public var processing: @MainActor () -> ProcessingState
        /// The running job's progress; nil before its first report.
        public var phase: @MainActor (UUID) -> JobPhase?
        /// A model download running on its own.
        public var install: @MainActor () -> DownloadFact?
        public var recording: @MainActor () -> RecordingState
        /// The note whose recorded audio is still being written.
        public var finishing: @MainActor () -> UUID?
        public var transcribe: @MainActor (UUID, JobKind) async -> TranscribeOutcome
        public var startOver: @MainActor (UUID) async -> TranscribeOutcome
        /// Stop and keep progress.
        public var stop: @MainActor (UUID) -> Void
        public var dequeue: @MainActor (UUID) -> Void
        /// Saves a note's change.
        public var update: @MainActor (UUID, @escaping @Sendable (inout Note) -> Void) -> Void
        /// Keeps the active recorder’s title in sync with a Library rename before it seals the note.
        public var setRecordingTitle: @MainActor (String) -> Void
        public var preserveFinishingTitle: @MainActor (UUID, String) -> Void = { _, _ in }
        /// Move to Recently Deleted (it asks first while the note is transcribing).
        public var trash: @MainActor (UUID) async -> Void
        /// Whether the speaker models are installed, so names carry over to a new version.
        public var speakerModelsReady: @MainActor () async -> Bool
        /// Whether OS cloud backup is enabled for the library (`nil` until read, so no privacy claim flashes first).
        public var cloudBackup: @MainActor () -> Bool?
        /// Optional local semantic search service backing `search_passages` and Hybrid RRF retrieval (D119).
        public var semanticSearch: SemanticSearchService?
        public var clock: any AppClock
        public var calendar: Calendar

        public init(notes: @escaping @MainActor () -> [Note], loading: @escaping @MainActor () -> Bool,
                    unavailable: @escaping @MainActor () -> Bool, processing: @escaping @MainActor () -> ProcessingState,
                    phase: @escaping @MainActor (UUID) -> JobPhase?, install: @escaping @MainActor () -> DownloadFact?,
                    recording: @escaping @MainActor () -> RecordingState, finishing: @escaping @MainActor () -> UUID?,
                    transcribe: @escaping @MainActor (UUID, JobKind) async -> TranscribeOutcome,
                    startOver: @escaping @MainActor (UUID) async -> TranscribeOutcome,
                    stop: @escaping @MainActor (UUID) -> Void, dequeue: @escaping @MainActor (UUID) -> Void,
                    update: @escaping @MainActor (UUID, @escaping @Sendable (inout Note) -> Void) -> Void,
                    trash: @escaping @MainActor (UUID) async -> Void,
                    speakerModelsReady: @escaping @MainActor () async -> Bool,
                    setRecordingTitle: @escaping @MainActor (String) -> Void = { _ in },
                    cloudBackup: @escaping @MainActor () -> Bool? = { true },
                    semanticSearch: SemanticSearchService? = nil,
                    clock: any AppClock, calendar: Calendar) {
            self.notes = notes; self.loading = loading; self.unavailable = unavailable; self.processing = processing
            self.phase = phase; self.install = install; self.recording = recording; self.finishing = finishing
            self.transcribe = transcribe; self.startOver = startOver; self.stop = stop; self.dequeue = dequeue
            self.update = update; self.trash = trash; self.speakerModelsReady = speakerModelsReady
            self.setRecordingTitle = setRecordingTitle
            self.cloudBackup = cloudBackup
            self.semanticSearch = semanticSearch
            self.clock = clock; self.calendar = calendar
        }
    }

    public static let searchDebounce = Duration.milliseconds(150)

    /// The search field's text, as typed.
    public var query = "" {
        didSet { if query != oldValue { scheduleSearch() } }
    }
    /// The trimmed query the results are for; it follows `query` after the debounce.
    public private(set) var searched = ""
    /// The per-device Library choice. Read before the first projection, never restored by a view.
    public static let favoritesKey = "library.favoritesOnly"
    public var favoritesOnly = false {
        didSet {
            defaults?.set(favoritesOnly, forKey: Self.favoritesKey)
            if searchOpen { searchStarred = favoritesOnly }
        }
    }
    public var searchStarred = false
    public var searchSpeaker: String? {
        didSet { if searchSpeaker != oldValue { search() } }
    }
    public var recordedByMe = false
    private var searchOpen = false
    @ObservationIgnored private let defaults: UserDefaults?
    /// D14 search-only filter: transient, reset when the query closes, never scene-persisted.
    public var searchDate: SearchDate = .any
    /// The confirmation or form open over the Library.
    public var dialog: LibraryDialog?
    /// The speaker models are installed (Transcribe again says "Speaker names carry over.").
    public private(set) var speakerModelsReady = false
    /// The start of the local day the rows were built for, observed, so the view reads the rows again (the date
    /// filters, the sections and the relative dates) when `clockChanged()` finds a new day.
    private var day: Date

    @ObservationIgnored public var onEffect: (@MainActor (LibraryEffect) -> Void)?
    @ObservationIgnored let ports: Ports
    @ObservationIgnored private var index = LibraryIndex()
    @ObservationIgnored private var indexedRevision = 0
    /// A local observable dependency for every row input, including capture/job changes behind ports.
    /// Views must not rely on transitive observation through those closures to refresh a retained row.
    private(set) var presentationRevision = 0
    /// List structure excludes the recording clock. Only the live row/card reads that clock.
    private var listContext = RowContext()
    @ObservationIgnored private var contextBackup: Bool?
    @ObservationIgnored private var pendingSearch: Task<Void, Never>?
    @ObservationIgnored private var pendingNotes: Task<Void, Never>?
    @ObservationIgnored private var pendingContext: Task<Void, Never>?
    /// The last search's results: for `query` over the notes at `revision` of the index.
    private var found: Found?
    /// The search running off the main actor.
    @ObservationIgnored private var running: (query: String, speaker: String?, task: Task<Void, Never>)?

    private struct Found {
        let query: String
        let speaker: String?
        let revision: Int
        let hits: [LibraryIndex.Hit]
    }

    public init(ports: Ports, defaults: UserDefaults? = nil) {
        self.defaults = defaults
        self.favoritesOnly = defaults?.bool(forKey: Self.favoritesKey) ?? false
        day = ports.calendar.startOfDay(for: ports.clock.now)
        self.ports = ports
        observeNotes()
        observeContext()
    }

    /// Whether a query is open: the rows are the flat results.
    public var isSearching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            (searchOpen && (searchStarred != favoritesOnly || searchSpeaker != nil || recordedByMe || searchDate != .any))
    }

    public var content: LibraryContent {
        makeContent(context: RowContext(processing: ports.processing(), recording: ports.recording()))
    }

    /// Stable projection for a lazy list. Its active recording row supplies its duration in a leaf view.
    public var listContent: LibraryContent { makeContent(context: listContext) }

    private func makeContent(context: RowContext) -> LibraryContent {
        _ = presentationRevision
        let now = ports.clock.now, calendar = ports.calendar
        let loading = ports.loading(), unavailable = ports.unavailable()
        let live = favoritesOnly ? index.entries.filter(\.note.isFavorite) : index.entries
        _ = day // a new local day rebuilds the sections, the relative dates and the date filter
        let audioOnly = index.entries.contains { $0.note.status == .audioOnly && $0.note.transcript.isEmpty }
        var facts = LibraryFacts(loading: loading, liveNotes: index.entries.count, audioOnly: audioOnly,
                                 unavailable: unavailable)
        guard isSearching else {
            facts.results = live.count
            let emptyState = LibraryMapping.emptyState(facts, favoritesOnly: favoritesOnly)
            let hero = LibraryMapping.firstRunHero(facts, cloudBackup: ports.cloudBackup())
            return LibraryContent(loading: loading, sections: LibraryMapping.sections(live, context: context, now: now, calendar: calendar),
                                  emptyState: emptyState, hero: hero, facts: facts)
        }
        // Query and speaker identify the asynchronous work. Other chips filter these hits synchronously.
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let foundTrimmed = found?.query.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let found, found.speaker == searchSpeaker, trimmed.isEmpty == foundTrimmed.isEmpty else {
            return LibraryContent(loading: loading, results: [],
                                  emptyState: unavailable ? .unavailable : nil, facts: facts)
        }
        let current = found.revision == index.revision ? found.hits : index.current(found.hits, query: SearchQuery(found.query), speaker: found.speaker)
        let interval = searchDate.interval(now: now, calendar: calendar)
        let hits = current.filter {
            let note = $0.entry.note
            return (!searchStarred || note.isFavorite) &&
                (!recordedByMe || MeetingProvenance.of(note) == .own) &&
                (interval.map { range in
                    note.meetingTime.isWithin(range, calendar: calendar)
                } ?? true)
        }
        // A new query shows the last results until the search over them answers.
        if found.query == searched {
            facts.query = searched
            facts.results = hits.count
        }
        let emptyState: LibraryEmptyState? = unavailable ? .unavailable
            : (!loading && !facts.query.isEmpty && hits.isEmpty ? .noMatch(facts.query) : nil)
        return LibraryContent(loading: loading, results: LibraryMapping.results(hits, context: context, now: now, calendar: calendar),
                              emptyState: emptyState, facts: facts)
    }

    /// Every named speaker in the Library, independent of the current query and filters.
    public var searchSpeakers: [String] {
        _ = presentationRevision
        var seen = Set<String>()
        return index.entries.flatMap { LibraryIndex.namedSpeakers($0.note).map(\.name) }
            .filter { seen.insert($0.folding(options: .caseInsensitive, locale: nil)).inserted }
            .sorted { $0.caseInsensitiveCompare($1) == .orderedAscending }
    }

    public func beginSearch() {
        guard !searchOpen else { return }
        searchOpen = true
        searchStarred = favoritesOnly
        search()
    }

    public func closeSearch() {
        query = ""
        resetSearchFilters()
    }

    private func resetSearchFilters() {
        searchOpen = false
        searchStarred = favoritesOnly
        searchSpeaker = nil
        searchDate = .any
        recordedByMe = false
    }

    /// The note of a row, as the rows were last built.
    public func note(_ id: UUID) -> Note? { index.entry(id)?.note }

    /// The recording card, while a capture is active.
    public var recordingCard: LibraryMapping.RecordingCard? { LibraryMapping.recordingCard(ports.recording()) }

    /// The transcription banner.
    public var progress: ProgressBanner? {
        let processing = ports.processing()
        return LibraryMapping.progress(processing, phase: processing.running.flatMap { ports.phase($0.noteID) },
                                       install: ports.install())
    }

    /// What the long press on a row offers; nil for a note no longer in the Library.
    public func menu(_ id: UUID) -> LibraryRowMenu? {
        _ = presentationRevision
        guard let note = index.entry(id)?.note else { return nil }
        let processing = ports.processing(), finishing = ports.finishing() == id
        return LibraryRowMenu(isFavorite: note.isFavorite, recording: note.isRecording && ports.recording().noteID == id,
                        transcribe: LibraryMapping.transcribeAction(note, job: processing.jobs[id],
                                                                    voiceModelReady: speakerModelsReady),
                        transcribeWaits: finishing, export: TranscriptExports.availability(of: note),
                        exportsDocument: !note.transcript.isEmpty && !processing.isRunning(id) && !finishing)
    }

    // MARK: Events

    /// A tap on a row: the note being recorded returns to the Recording screen; any other opens with the search query,
    /// so the in-note search starts with it.
    public func open(_ id: UUID) {
        if RowContext(processing: ports.processing(), recording: ports.recording()).activeNoteID == id,
           ports.notes().first(where: { $0.id == id })?.audio == .live {
            onEffect?(.openRecording)
            return
        }
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        onEffect?(.openNote(.note(id, query: query.isEmpty ? nil : query)))
    }

    /// The banner: the running note, or Settings for a download on its own.
    public func openProgress() {
        if let running = ports.processing().running?.noteID { onEffect?(.openNote(.note(running))) } else { onEffect?(.openSettings) }
    }

    /// Resume on a paused row and Try again on a failed one: the job's own kind goes to the back of the queue. A final
    /// failure opens the note instead, which tells why; without consent the model download opens.
    public func resume(_ id: UUID) async {
        let job = ports.processing().jobs[id]
        if let job, let note = ports.notes().first(where: { $0.id == id }),
           LibraryMapping.isFinalFailure(job, noNewVersion: LibraryMapping.transcribeAgainRefused(note)) {
            onEffect?(.openNote(.note(id)))
            return
        }
        await transcribe(id, kind: job?.kind ?? .transcribe)
    }

    /// Transcribe or Transcribe again: without consent the model download opens; a refusal says why.
    public func transcribe(_ id: UUID, kind: JobKind) async {
        handle(await ports.transcribe(id, kind), for: id)
    }

    /// A row of the actions menu (Android `LibraryViewModel.sheetAction`). Rename, Start over and a Transcribe again
    /// that replaces the versions open their dialog; the exports and Document info open the note, which starts them.
    public func perform(_ action: NoteAction, on id: UUID) async {
        guard let note = ports.notes().first(where: { $0.id == id }) else { return }
        switch action {
        case .toggleStar: ports.update(id) { $0.isFavorite.toggle() }
        case .rename: dialog = .rename(id)
        case .setDateTime: dialog = .setDateTime(id)
        case .transcribe: await transcribe(id, kind: .transcribe)
        case .transcribeAgain:
            if LibraryMapping.transcribeAgainRefused(note) { return }
            if LibraryMapping.needsFreshConfirmation(note) { dialog = .transcribeFresh(id) } else { await transcribe(id, kind: .transcribeAgain) }
        case .stop: ports.stop(id)
        case .removeFromQueue: ports.dequeue(id)
        case .resume: await transcribe(id, kind: ports.processing().jobs[id]?.kind ?? .transcribe)
        case .startOver: dialog = .startOver(id)
        case .export(let format): onEffect?(.openNote(.note(id, start: .export(format))))
        case .exportDocument: onEffect?(.openNote(.note(id, start: .exportDocument)))
        case .shareAudio: onEffect?(.openNote(.note(id, start: .shareAudio)))
        case .documentInfo: onEffect?(.openNote(.note(id, start: .documentInfo)))
        case .moveToTrash: await ports.trash(id)
        }
    }

    /// The open confirmation's action (Android `confirmDialog`): Start over, or the fresh Transcribe again. Rename
    /// confirms with `rename(_:to:)`.
    public func confirmDialog() async {
        guard let dialog else { return }
        await confirm(dialog)
    }

    /// The action of `dialog`, as it was presented (an alert may have cleared `dialog` before its button runs).
    public func confirm(_ dialog: LibraryDialog) async {
        if self.dialog == dialog { self.dialog = nil }
        switch dialog {
        case .rename, .setDateTime: break
        case .startOver(let id): handle(await ports.startOver(id), for: id)
        case .transcribeFresh(let id): await transcribe(id, kind: .transcribeAgain)
        }
    }

    public func dismissDialog() { dialog = nil }

    /// Rename's Save: the trimmed title, at most `NoteTitles.maxLength`, stored only when it changed. Saving a
    /// generated title as it is makes it the person's. A blank title keeps the dialog open and returns false.
    @discardableResult
    public func rename(_ id: UUID, to title: String) -> Bool {
        guard let cleaned = NoteTitles.clean(title) else { return false }
        if dialog == .rename(id) { dialog = nil }
        let current = note(id)
        if current?.title != cleaned || current?.titleSource != .user {
            let recording = ports.recording()
            if recording.activeRecording?.noteID == id {
                ports.setRecordingTitle(cleaned)
            } else if recording == .finishing(noteID: id) {
                ports.preserveFinishingTitle(id, cleaned)
            }
            ports.update(id) { $0.rename(to: cleaned) }
        }
        return true
    }

    /// Set date and time's Save (D112 / L-87): stores the user-chosen start instant and its explicit UTC offset.
    public func setDateTime(_ id: UUID, to date: Date, timeZone: TimeZone? = nil) {
        if dialog == .setDateTime(id) { dialog = nil }
        let zone = timeZone ?? ports.calendar.timeZone
        ports.update(id) { SetMeetingDate.apply(date: date, timeZone: zone, to: &$0) }
    }

    /// The app became active or the system says the day or the clock changed: a new local day redraws the rows,
    /// even with the query and the notes unchanged (a search left open across midnight). The same day changes nothing.
    public func clockChanged() {
        let today = ports.calendar.startOfDay(for: ports.clock.now)
        if today != day { day = today }
    }

    /// Asks whether the speaker models are installed, for Transcribe again's "Speaker names carry over."
    public func refreshSpeakerModels() async { speakerModelsReady = await ports.speakerModelsReady() }

    /// Waits until the index has the latest notes and the search asked for last has answered (tests).
    public func settle() async {
        while pendingNotes != nil || pendingContext != nil || pendingSearch != nil || running != nil {
            await pendingContext?.value
            await pendingNotes?.value
            await pendingSearch?.value
            await running?.task.value
        }
    }

    func handle(_ outcome: TranscribeOutcome, for id: UUID) {
        switch outcome.followUp {
        case .openModelDownload: onEffect?(.openModelDownload(noteID: id))
        case .refused(let refusal): onEffect?(.refused(refusal))
        case .none: break
        }
    }
}

/// The Library's index of the notes, kept up to date as they change, and its search, run off the main actor after
/// the debounce.
private extension LibraryScreenModel {
    /// Indexes the notes now and again each time they change: the change is observed, and the index is brought up to
    /// date on the main actor right after it.
    func observeNotes() {
        pendingNotes = nil
        let notes = withObservationTracking { ports.notes() } onChange: { [weak self] in
            // The stores change on the main actor, so the update is scheduled right away and `settle()` sees it.
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.notesChanged() }
            } else {
                Task { @MainActor [weak self] in self?.notesChanged() }
            }
        }
        index.update(notes)
        guard index.revision != indexedRevision else { return }
        indexedRevision = index.revision
        presentationRevision &+= 1
        if let semanticSearch = ports.semanticSearch {
            Task { await semanticSearch.syncNotes(notes) }
        }
        if searchOpen, found?.revision != indexedRevision { search() }
    }

    func notesChanged() {
        guard pendingNotes == nil else { return }
        pendingNotes = Task { @MainActor [weak self] in self?.observeNotes() }
    }

    /// Capture and queue state can change without a note write. Publish their changes through the
    /// model's own observable revision, so lazy rows also refresh while another screen covers them.
    func observeContext() {
        pendingContext = nil
        let (context, backup) = withObservationTracking {
            var context = RowContext(processing: ports.processing(), recording: ports.recording())
            context.recordingElapsed = 0
            return (context, ports.cloudBackup())
        } onChange: { [weak self] in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.contextChanged() }
            } else {
                Task { @MainActor [weak self] in self?.contextChanged() }
            }
        }
        if listContext != context || contextBackup != backup {
            listContext = context
            contextBackup = backup
            presentationRevision &+= 1
        }
    }

    func contextChanged() {
        guard pendingContext == nil else { return }
        pendingContext = Task { @MainActor [weak self] in self?.observeContext() }
    }

    /// Searches the notes for `searched` off the main actor, a thousand notes being more than a frame's work; the
    /// tokens it works out are kept for the next search. A search over notes that changed meanwhile still publishes
    /// its results, then runs again over the new notes; a new query cancels it.
    func search() {
        let query = searched, speaker = searchSpeaker
        if let running {
            if running.query == query && running.speaker == speaker { return } // it searches again over the new notes when it answers
            running.task.cancel()
        }
        let snapshot = index, revision = index.revision
        let semanticSearch = ports.semanticSearch
        let calendar = ports.calendar
        let task = Task { [weak self] in
            let work = Task.detached(priority: .userInitiated) { () async -> ([LibraryIndex.Hit], LibraryIndex) in
                var copy = snapshot
                let parsed = SearchQuery(query)
                let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                let unsearchableSpeakerQuery = speaker != nil && !trimmed.isEmpty && parsed == nil
                var hits = unsearchableSpeakerQuery ? [] : copy.search(parsed, speaker: speaker)
                if let semanticSearch, !trimmed.isEmpty, speaker == nil {
                    let notes = copy.entries.map(\.note)
                    let matches = await semanticSearch.searchPassages(query: trimmed, notes: notes, calendar: calendar)
                    var seen = Set(hits.map(\.entry.note.id))
                    for match in matches {
                        guard let noteID = match.noteID,
                              seen.insert(noteID).inserted,
                              let entry = copy.entry(noteID) else { continue }
                        hits.append(LibraryIndex.Hit.semantic(entry: entry, passageText: match.text, query: parsed))
                    }
                }
                return (hits, copy)
            }
            let (hits, searched) = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard let self, !Task.isCancelled else { return }
            index.adoptTokens(from: searched)
            found = Found(query: query, speaker: speaker, revision: revision, hits: hits)
            running = nil
            if self.searched == query, revision != index.revision { search() }
        }
        running = (query, speaker, task)
    }

    func scheduleSearch() {
        pendingSearch?.cancel()
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // Clearing the text drops transient choices while leaving the chip row ready for filter-only search.
        if text.isEmpty { resetSearchFilters(); beginSearch() } else { beginSearch() }
        guard text != searched else { pendingSearch = nil; return }
        guard !text.isEmpty else {
            searched = ""
            found = nil
            running?.task.cancel()
            running = nil
            pendingSearch = nil
            search()
            return
        }
        pendingSearch = Task { [weak self, clock = ports.clock] in
            do { try await clock.sleep(for: Self.searchDebounce) } catch { return }
            guard let self, !Task.isCancelled else { return }
            pendingSearch = nil
            searched = text
            search()
        }
    }
}
