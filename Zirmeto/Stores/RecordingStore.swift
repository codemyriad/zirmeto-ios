import Foundation
import Observation
import SwiftUI
import ZirmetoEngine
import ZirmetoNotebook

/// The app's side of recording: the controller and the Recording screen's model from ZirmetoEngine, the navigation
/// they ask for, the Live Activity's buttons, bookmarks, and the recovery at launch.
@MainActor @Observable final class RecordingStore {
    let controller: RecordingController
    let screen: RecordingScreenModel
    /// Recordings recovered at this launch, oldest first, for the "recording recovered" notice; `contribute(to:)`
    /// leaves out the ones no longer in the library.
    private(set) var recovered: [RecoveredRecording] = []
    /// When a finished recording last stayed in its original quality because its compression failed; nil once the
    /// notice is closed.
    private(set) var compressionFailedAt: Date?

    @ObservationIgnored private let recovery: CaptureRecovery
    /// Notes rebuilt from bare audio at this launch, until they are reported with the repaired ones.
    @ObservationIgnored private var rebuilt: [RecoveredRecording] = []
    @ObservationIgnored private let library: LibraryStore
    @ObservationIgnored private let playback: PlaybackStore
    @ObservationIgnored private let router: Router

    struct Parts {
        var environment: AppEnvironment
        var library: LibraryStore
        var processing: ProcessingStore
        var playback: PlaybackStore
        var settings: SettingsStore
        var notices: NoticeCenter
        var router: Router
        var ready: @MainActor () async -> Void
        var recordingNotes: (any RecordingNotes)? = nil
        var precompute: (any RecordingPrecomputing)? = nil
        var liveTranscript: RecordingLiveTranscript? = nil
    }

    init(_ parts: Parts) {
        let environment = parts.environment
        let locale = environment.locale, timeZone = environment.timeZone
        library = parts.library; playback = parts.playback; router = parts.router
        controller = RecordingController(parts: .init(
            ready: parts.ready, notes: parts.recordingNotes ?? LibraryRecordingNotes(library: parts.library), capture: environment.capture, storage: environment.storage,
            audio: environment.audio, settings: parts.settings, handoff: ProcessingHandoff(parts.processing),
            consent: .recorded(settings: parts.settings, speech: environment.transcriber, speakers: environment.analyzer,
                                  parakeetReady: { [models = environment.models] in ModelCatalog.parakeet.ready(in: models) }),
            liveActivity: environment.liveActivity, notifier: environment.notifier, clock: environment.recordingClock ?? environment.clock,
            defaultTitle: { RecordingCopy.defaultTitle(RecordingTitles.dateTime($0, locale: locale, timeZone: timeZone)) },
            precompute: parts.precompute))
        let transcriber = environment.transcriber, settings = parts.settings
        screen = RecordingScreenModel(controller: controller, ports: .init(
            permission: environment.microphone,
            modelsMissing: {
                let status = await transcriber.assetStatus(locale: Locale(identifier: settings.speechLanguage))
                return status != .ready && status != .unsupported
            },
            askNotificationsOnce: { [notices = parts.notices] in await notices.askNotificationsOnce() }),
            liveTranscript: parts.liveTranscript ?? RecordingLiveTranscript())
        recovery = CaptureRecovery(audio: environment.audio, repairer: CAFCaptureRepairer(), clock: environment.clock,
                                   recoveredTitle: { RecordingCopy.recoveredTitle(RecordingTitles.day($0, locale: locale, timeZone: timeZone)) })
        screen.onEffect = { [weak self] in self?.perform($0) }
        router.onRecordingSetupRemoved = { [weak self] in self?.screen.cancelPendingStart() }
        router.onPathChanged = { [weak self] old, new in self?.handlePathChange(from: old, to: new) }
        let clock = environment.clock
        controller.onCompressionFailed = { [weak self] _ in self?.compressionFailedAt = clock.now }
        controller.onStartCommitted = { [weak self] noteID in
            guard let self, self.router.path.last == .recording else { return }
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                self.router.replaceRecording(with: noteID)
            }
        }
        controller.observe { [weak self] state in
            self?.playback.setBlocked(state.inProgress)
        }
        RecordingIntentRouter.handler = { [weak self] action, noteID in self?.perform(action, for: noteID) }
    }

    var state: RecordingState { controller.state }

    var isBusy: Bool {
        switch state {
        case .starting, .finishing: true
        default: false
        }
    }

    /// The note whose audio is still being sealed or compressed.
    var finishingNoteID: UUID? {
        if case .finishing(let id) = state { return id }
        return controller.finalizing.first
    }

    /// The note belonging to an active or finishing recording (nil while idle, starting, or ended).
    private var inProgressNoteID: UUID? {
        switch state {
        case .active(let active): active.noteID
        case .finishing(let id): id
        case .idle, .starting, .ended: nil
        }
    }

    /// Shows the Recording screen in the unified meeting view and starts a recording there, or returns to the one in progress.
    /// Every fresh capture uses the transient `.recording` setup route rather than reopening a previous failed note.
    func start() async {
        router.presentRecording(noteID: inProgressNoteID)
        await screen.enter()
    }

    /// Back to the recording in progress (the Live Activity's tap or Library active recording card).
    func returnToRecording() {
        if let id = inProgressNoteID ?? screen.ended?.noteID {
            router.presentRecording(noteID: id)
        } else if state.inProgress || screen.ended != nil {
            router.presentRecording()
        }
    }

    /// "Mark a moment": a bookmark at the time captured now.
    func addBookmark() {
        guard let id = state.activeRecording?.noteID else { return }
        let time = controller.currentElapsed, bookmark = UUID()
        library.update(id) { $0.addBookmark(at: time, id: bookmark) }
    }

    /// Whether the app is on screen: automatic stops in the background are notified, and coming back may start a
    /// recording that was waiting for microphone access.
    func appActivityChanged(isActive: Bool) {
        controller.isAppActive = isActive
        if isActive { screen.appBecameActive() }
    }

    // MARK: Launch

    /// Before the notes are read: notes for directories that kept their audio but lost `note.json`.
    func rebuildBareDirectories() async {
        guard let root = library.root, let repository = try? NoteRepository(root: root) else { return }
        rebuilt = await recovery.rebuild(in: repository)
    }

    /// After: repairs the captures that were live when Zirmeto closed, and reports them with the rebuilt notes.
    func recoverInterrupted() async {
        guard let store = library.noteStore else { return }
        let repaired = await recovery.recover(in: store, activeNoteID: state.noteID)
        await library.refresh() // The reconcile that follows reads the mirror.
        recovered = (rebuilt + repaired).sorted { $0.createdAt < $1.createdAt }
        rebuilt = []
    }

    // MARK: Notices

    /// Adds the recovered recordings still in the library (not deleted, not in Recently Deleted) and a failed
    /// compression to the facts the banners are built from.
    func contribute(to facts: inout NoticeFacts) {
        facts.recovered = recovered.filter { library.note($0.noteID).map { $0.trashedAt == nil } ?? false }
        facts.compressionFailedAt = compressionFailedAt
    }

    /// The user closed a recording notice.
    func dismissNotice(_ kind: BannerKind) {
        if kind == .recCompressionFailed { compressionFailedAt = nil }
    }

    /// Track departure from the topmost active, finishing, or finish-lookup recording note (native Back, iPad
    /// sidebar selection, or another meeting pushed on top via notification) so deferred `.openNote` navigation
    /// after sealing or model lookup never hijacks the user's newer route.
    private func handlePathChange(from old: [Route], to new: [Route]) {
        guard let id = inProgressNoteID ?? screen.pendingFinishNoteID else { return }
        let wasTop = old.last?.noteID == id
        let isTop = new.last?.noteID == id
        if wasTop && !isTop {
            screen.markDismissed()
        }
    }

    // MARK: Effects

    private func perform(_ effect: RecordingEffect) {
        switch effect {
        case .close:
            router.dismissRecording(activeNoteID: inProgressNoteID ?? screen.ended?.noteID)
        case .openSettings:
            openSystemSettings()
        case .show:
            router.presentRecording(noteID: inProgressNoteID ?? screen.ended?.noteID)
        case .openNote(let id, let modelDownload):
            if router.path.last == .recording {
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    router.replaceRecording(with: id)
                }
            } else {
                router.openNote(id)
            }
            if modelDownload { router.offerModelDownload(for: id) }
        }
    }

    /// A Live Activity button; one left by an earlier recording does nothing.
    private func perform(_ action: RecordingIntentAction, for noteID: UUID) {
        guard state.activeRecording?.noteID == noteID else { return }
        switch action {
        case .pause: controller.pause()
        case .resume: controller.resume()
        case .finish: controller.finish()
        }
    }
}
