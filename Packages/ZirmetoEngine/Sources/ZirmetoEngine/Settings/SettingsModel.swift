import Foundation
import Observation
import ZirmetoNotebook

/// What the Settings screen reads and changes. The app binds it to its stores, so the properties are observed through
/// them; tests pass a fake.
@MainActor public protocol SettingsPorts: AnyObject {
    /// The status of each model part, live (installs and a running job's download included); a part not read yet is
    /// missing.
    var modelStatuses: [ModelPart: ModelPartStatus] { get }
    /// Whether the user agreed to download `part`'s models.
    func consented(to part: ModelPart) -> Bool
    func size(of part: ModelPart) -> ModelSize
    /// Reads the installed models again.
    func refreshModels() async
    /// The languages of speech on offer, each marked when its assets are installed.
    func speechLanguages() async -> [SpeechLanguage]
    /// The recognizer this device transcribes with.
    var recognizer: SpeechRecognizer { get }
    /// What the system offers (Apple speech).
    var platform: PlatformFacts { get }
    /// Saved voices.
    var voices: Int { get }
    /// Notes in Recently Deleted.
    var trash: Int { get }
    /// Every note, Recently Deleted included; the totals leave those out.
    var notes: [Note] { get }
    /// Notifications are turned off for Zirmeto.
    var notificationsOff: Bool { get }
    /// Reads the notification permission again.
    func refreshNotices() async
    /// `CFBundleShortVersionString`.
    var version: String { get }
    /// Whether `part` is a downloaded, non-bundled model that can currently be removed (ready and idle).
    func canRemove(_ part: ModelPart) -> Bool
    /// Removes the downloaded files of `part` on disk, updates selection/consent, and refreshes model status.
    /// Returns `true` only when removing the active speech model fell back to Whistle (so Settings shows
    /// `models.parakeetUltra.removedFallback`).
    func removeModel(_ part: ModelPart) async throws -> Bool
}

public extension SettingsPorts {
    func canRemove(_ part: ModelPart) -> Bool { false }
    func removeModel(_ part: ModelPart) async throws -> Bool { false }
}

/// The model queued for HARMONY §7 confirmation 6 (`D117`, `D-1343`).
public struct ModelRemovalPrompt: Hashable, Sendable, Identifiable {
    public var part: ModelPart
    /// Installed size in bytes from the manifest (`ModelCatalog`), for `confirm.removeModel.body`.
    public var installedBytes: Int64
    public var id: ModelPart { part }
    public init(part: ModelPart, installedBytes: Int64) {
        self.part = part
        self.installedBytes = installedBytes
    }
}

/// Settings: the model rows, the counts of the Privacy rows, the library totals, the version and the
/// notifications-off banner; each row's tap is an `Effect` for the screen to carry out.
@MainActor @Observable public final class SettingsModel {
    public enum Effect: Hashable, Sendable {
        case open(Route)
        /// Zirmeto's notification settings ("Turn on").
        case openNotificationSettings
        /// Zirmeto's page in the Settings app, where iOS sets its language.
        case openAppLanguageSettings
    }

    /// The Your library totals: notes outside Recently Deleted, and their audio.
    public struct LibraryTotals: Hashable, Sendable {
        public var notes: Int
        public var duration: TimeInterval
        public init(notes: Int, duration: TimeInterval) { self.notes = notes; self.duration = duration }
    }

    /// The languages of speech on offer, as last read; empty until the screen appears.
    public private(set) var speechLanguages: [SpeechLanguage] = []
    /// Non-nil while HARMONY §7 confirmation 6 is open (`D117`).
    public private(set) var pendingRemoval: ModelRemovalPrompt?
    /// True while confirmed file deletion is running off-main.
    public private(set) var isRemovingModel = false
    /// True after removing the active speech model fell back to Whistle (`models.parakeetUltra.removedFallback`).
    public private(set) var speechRemovedFallbackVisible = false

    @ObservationIgnored private let ports: any SettingsPorts
    @ObservationIgnored public var onEffect: (Effect) -> Void = { _ in }

    public init(ports: any SettingsPorts) {
        self.ports = ports
    }

    /// The On-device models rows, in `ModelPart` order.
    public var models: [ModelRow] {
        ModelRows.rows(ports.modelStatuses, consented: ports.consented(to:), size: ports.size(of:))
    }

    public var voices: Int { ports.voices }
    public var trash: Int { ports.trash }
    public var version: String { ports.version }
    public var notificationsOff: Bool { ports.notificationsOff }
    public var library: LibraryTotals { Self.totals(of: ports.notes) }

    /// The screen is shown: the models, the languages and the notification permission are read again.
    public func appeared() async {
        await ports.refreshNotices()
        await ports.refreshModels()
        speechLanguages = await ports.speechLanguages()
        if models.first(where: { $0.part == .speech })?.status == .ready {
            speechRemovedFallbackVisible = false
        }
    }

    /// Zirmeto is back on the screen: the notification permission may have changed in the Settings app, and models
    /// may have been installed or removed meanwhile.
    public func resumed() async {
        await ports.refreshNotices()
        await ports.refreshModels()
        speechLanguages = await ports.speechLanguages()
        if models.first(where: { $0.part == .speech })?.status == .ready {
            speechRemovedFallbackVisible = false
        }
    }

    /// Whether Transcription shows the Speech language picker: only Apple Speech takes a language (its models are per
    /// language); Parakeet hears it, so a Parakeet device has no picker, as Android has none. A system without Apple
    /// speech has no picker whatever the recognizer.
    public var showsSpeechLanguage: Bool { ports.platform.asksForSpeechLanguage(ports.recognizer) }

    /// The Speech language picker's entries: the languages on offer sorted by `name`, preceded by the chosen one when
    /// it is not on offer (the picker never drops it). An entry whose assets are on the device shows "· Installed".
    public func languageOptions(chosen: String, name: (String) -> String) -> [SpeechLanguage] {
        Self.languageOptions(speechLanguages, chosen: chosen, name: name)
    }

    public nonisolated static func languageOptions(_ languages: [SpeechLanguage], chosen: String,
                                                   name: (String) -> String) -> [SpeechLanguage] {
        let offered = languages.sorted { name($0.id) < name($1.id) }
        guard !offered.contains(where: { $0.id == chosen }) else { return offered }
        return [SpeechLanguage(id: chosen, installed: false)] + offered
    }

    /// A Not downloaded row opens the model download screen with no note; so does a Failed row, whose Download
    /// starts the download again. Other rows do nothing. Pass `fromSwitch: true` only when opened by flipping a
    /// speaker toggle on, so "Not now" reverts that switch.
    public func openModel(_ part: ModelPart, fromSwitch: Bool = false) {
        guard models.first(where: { $0.part == part })?.status.opensModelDownload == true else { return }
        onEffect(.open(.modelDownload(noteID: nil, part: part, fromSwitch: fromSwitch ? true : nil)))
    }

    public func openVoices() { onEffect(.open(.savedVoices)) }
    public func openTrash() { onEffect(.open(.trash)) }
    public func openLicenses() { onEffect(.open(.licenses)) }
    public func turnOnNotifications() { onEffect(.openNotificationSettings) }
    public func openAppLanguage() { onEffect(.openAppLanguageSettings) }

    /// Whether `part` may offer the low-prominence Remove trigger (`D117`).
    public func canRemove(_ part: ModelPart) -> Bool {
        !isRemovingModel && ports.canRemove(part)
    }

    /// Step 1 (`D117`): opens confirmation 6 without deleting any files.
    public func requestRemoveModel(_ part: ModelPart) {
        guard canRemove(part) else { return }
        pendingRemoval = ModelRemovalPrompt(part: part, installedBytes: Self.installedBytes(for: part))
    }

    /// Dismisses confirmation 6, leaving every file on disk intact.
    public func cancelRemoveModel() {
        pendingRemoval = nil
    }

    /// Step 2 (`D117`): deletes the downloaded model's files only after confirmation, re-checking removability and
    /// idle state to guard against stale/late confirmation. Takes the captured `prompt` from the alert's `presenting:`
    /// parameter so SwiftUI flipping `isPresented` to `false` before the async task starts cannot drop confirmation.
    public func confirmRemoveModel(_ prompt: ModelRemovalPrompt) async {
        if pendingRemoval == prompt { pendingRemoval = nil }
        guard canRemove(prompt.part) else { return }
        isRemovingModel = true
        defer { isRemovingModel = false }
        let fellBackToWhistle = (try? await ports.removeModel(prompt.part)) ?? false
        if prompt.part == .speech {
            speechRemovedFallbackVisible = fellBackToWhistle
        }
    }

    /// Convenience for callers that confirm the currently pending removal prompt directly.
    public func confirmRemoveModel() async {
        guard let prompt = pendingRemoval else { return }
        await confirmRemoveModel(prompt)
    }

    /// Installed bytes from the manifest (`ModelCatalog`), never typed by hand (HARMONY §12).
    public nonisolated static func installedBytes(for part: ModelPart) -> Int64 {
        switch part {
        case .speech: ModelPart.speech.primary.artifactBytes
        case .speakers, .voices: ModelCatalog.diarization.artifactBytes + ModelCatalog.voiceprint.artifactBytes
        }
    }

    /// Notes in Recently Deleted count in neither total.
    public nonisolated static func totals(of notes: [Note]) -> LibraryTotals {
        let live = notes.filter { $0.trashedAt == nil }
        return LibraryTotals(notes: live.count, duration: live.reduce(0) { $0 + max($1.duration, 0) })
    }
}
