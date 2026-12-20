import Foundation
import Testing
@testable import ZirmetoEngine
import ZirmetoEngineTesting
import ZirmetoNotebook

@MainActor private final class ConsentSwitch {
    var allowed = true
    var failure: JobFailure?
}

/// A transcription coordinator over real `NoteStore` and `JobStore` files in a temporary root, with a fake job
/// runner whose runs the test ends, fake saved progress, notifications and background time.
@MainActor final class QueueHarness {
    let root: URL
    let suite: String
    let clock: FakeClock
    let notes: NoteStore
    let jobs: JobStore
    let runner = FakeJobRunner()
    let checkpoints: FakeCheckpoints
    let notifier = FakeNotifier()
    let background = FakeBackgroundRunner()
    let settings: SettingsStore
    let progress = JobProgress()
    let coordinator: TranscriptionCoordinator
    private let consent: ConsentSwitch

    var speechFailure: JobFailure? {
        get { consent.failure }
        set { consent.failure = newValue }
    }

    /// Whether the models may be downloaded.
    var consented: Bool {
        get { consent.allowed }
        set { consent.allowed = newValue }
    }

    init(root: URL? = nil, suite: String? = nil, clock: FakeClock = FakeClock(), checkpoints: FakeCheckpoints = FakeCheckpoints(),
         recognizer: String? = nil, recognizerChoice: (@MainActor @Sendable () -> String?)? = nil, consentForRecognizer: (@MainActor @Sendable (String?) -> ModelConsent)? = nil,
         retiredRecognizers: Set<String> = [SpeechRecognizer.whistle.rawValue],
         fallbackRecognizer: (@MainActor @Sendable (Job, JobFailure) async -> String?)? = nil,
         onPreemptPrecompute: (@MainActor @Sendable () async -> Void)? = nil,
         onBeginAudioWork: (@Sendable () async -> Void)? = nil,
         onEndAudioWork: (@Sendable () async -> Void)? = nil,
         work: ((NoteStore) -> any JobCheckpoints)? = nil) throws {
        self.root = root ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        self.suite = suite ?? "zirmeto.queue-tests.\(UUID().uuidString)"
        self.clock = clock
        self.checkpoints = checkpoints
        notes = try NoteStore(root: self.root)
        jobs = JobStore(repository: JobRepository(root: self.root))
        settings = SettingsStore(defaults: UserDefaults(suiteName: self.suite)!, clock: clock, defaultLanguage: "it-IT")
        let consent = ConsentSwitch()
        self.consent = consent
        let parts = TranscriptionCoordinator.Parts(
            jobs: jobs, notes: notes, runner: runner, checkpoints: work?(notes) ?? checkpoints,
            consent: ModelConsent(unavailability: { kind, _ in kind == .speakersOnly ? nil : consent.failure }) { _, _ in consent.allowed }, notifier: notifier, background: background, clock: clock,
            progress: progress, recognizer: recognizer, recognizerChoice: recognizerChoice, consentForRecognizer: consentForRecognizer,
            fallbackRecognizer: fallbackRecognizer, retiredRecognizers: retiredRecognizers,
            onPreemptPrecompute: onPreemptPrecompute,
            onBeginAudioWork: onBeginAudioWork,
            onEndAudioWork: onEndAudioWork)
        coordinator = TranscriptionCoordinator(parts, settings: settings)
    }

    /// The launch work: the notes, then the queue repair.
    @discardableResult func start(visible: Bool = true) async throws -> ReconcileReport {
        try await notes.load()
        coordinator.setVisible(visible)
        return try await coordinator.reconcileOnStart()
    }

    /// A second launch over the same files, preferences and saved progress.
    func reopened() throws -> QueueHarness {
        try QueueHarness(root: root, suite: suite, clock: clock, checkpoints: checkpoints)
    }

    /// A launch over a copy of `harness`'s files and preferences as they are now, as after a kill at this point:
    /// whatever `harness` writes later never reaches it. Saved progress is shared.
    static func snapshot(of harness: QueueHarness) throws -> QueueHarness {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.copyItem(at: harness.root, to: root)
        let suite = "zirmeto.queue-tests.\(UUID().uuidString)"
        let source = UserDefaults(suiteName: harness.suite)!.persistentDomain(forName: harness.suite) ?? [:]
        UserDefaults(suiteName: suite)!.setPersistentDomain(source, forName: suite)
        return try QueueHarness(root: root, suite: suite, clock: harness.clock, checkpoints: harness.checkpoints)
    }

    /// A plain note, as a finished recording leaves it.
    func note(_ title: String) async throws -> UUID {
        var note = Note(title: title, createdAt: clock.now, audioFilename: "audio.m4a")
        note.duration = 4
        try await notes.save(note)
        return note.id
    }

    func job(_ id: UUID) async -> Job? { await jobs.job(id) }

    /// The `index`th run, once the coordinator started it.
    func run(_ index: Int) async throws -> FakeJobRun { try await runner.run(index) }

    func waitUntil(_ what: Comment = "the condition holds", timeout: Duration = .seconds(30),
                   _ condition: @MainActor () async -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !(await condition()) {
            guard clock.now < deadline else {
                Issue.record("Timed out waiting until \(what)")
                throw FakeTimeout()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Lets queued work that should not happen show itself, before a check that it did not: the main-actor tasks the
    /// test started reach their first wait, then the coordinator is quiet (E1: a state, not 150 ms that a busy host
    /// could let pass before anything ran). Quiet is no section of the queue running or waiting, and no drain loop,
    /// or one waiting in a run the test has not ended. Work that should not start would by then have started a run.
    func settle() async throws {
        for _ in 0..<10 { await Task.yield() }
        try await waitUntil("the coordinator is quiet") {
            !coordinator.lock.isBusy && coordinator.lock.waiting == 0
                && (!coordinator.isDraining || runner.runs.contains { !$0.hasEnded })
        }
    }

    /// Whether a section of the queue runs now, and how many wait for it: what a test waits on to know that a call
    /// reached the queue's serial section behind one it keeps busy.
    var sectionBusy: Bool { coordinator.lock.isBusy }
    var sectionWaiting: Int { coordinator.lock.waiting }
    /// An activation has claimed the resume of the system's pause and is queueing the jobs again.
    var activationClaimed: Bool { coordinator.resumingSystemPause }
    /// A system stop's pause write has not run to its end yet.
    var systemStopPending: Bool { !coordinator.systemStopWrites.isEmpty }

    func tearDown() {
        try? FileManager.default.removeItem(at: root)
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }
}
