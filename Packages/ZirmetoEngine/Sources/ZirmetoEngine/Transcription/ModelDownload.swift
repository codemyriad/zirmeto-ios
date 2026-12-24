import Foundation
import Observation
import ZirmetoNotebook

/// The models a job still needs, the download each one shows and the free space their install asks for, as the Model
/// download screen shows them. On a downloaded-speech device (Cohere Transcribe 2 Nano or Parakeet Ultra) the figures
/// come from the catalog (`ModelPlan`): speech advertises the speech model alone, while a missing shared speech
/// detector counts toward the remaining transfer and install space. The two speaker models share one install group and
/// show their sizes separately. Apple Speech provides no advance size, so the screen omits the total and estimates the
/// required space.
public struct ModelDownloadPlan: Hashable, Sendable {
    /// Missing parts, in `ModelPart` order.
    public var missing: [ModelPart]
    /// Free space to have before the first byte; 0 when nothing is missing.
    public var requiredFreeBytes: Int64
    /// The plan of a note's speakers-only job (Identify speakers): it installs the speaker models and transcribes
    /// nothing.
    public var speakersOnly: Bool
    /// The download shown next to each missing part; Apple's speech assets have none.
    public var downloadBytes: [ModelPart: Int64]
    /// Remaining compressed bytes still needed for each missing part after subtracting reusable `.part` data.
    public var remainingBytes: [ModelPart: Int64]
    /// The speech recognizer this plan downloads for when `.speech` is missing.
    public var recognizer: SpeechRecognizer
    /// Presentation separates the two speaker models without changing the install/consent group.
    public var displayParts: [ModelPart]
    public var displayBytes: [ModelPart: Int64]

    public init(missing: [ModelPart], requiredFreeBytes: Int64, speakersOnly: Bool = false,
                downloadBytes: [ModelPart: Int64] = [:], remainingBytes: [ModelPart: Int64]? = nil,
                recognizer: SpeechRecognizer = .appleSpeech) {
        self.missing = ModelPart.allCases.filter(missing.contains)
        self.requiredFreeBytes = requiredFreeBytes
        self.speakersOnly = speakersOnly
        self.downloadBytes = downloadBytes.filter { missing.contains($0.key) }
        self.remainingBytes = (remainingBytes ?? downloadBytes).filter { missing.contains($0.key) }
        self.recognizer = recognizer
        self.displayParts = self.missing
        self.displayBytes = self.downloadBytes
    }

    /// The plan for `missing`, asking for `speechInstallBytes` for the speech model and `speakersInstallBytes` (what
    /// the speaker models' installer checks, `SpeakerAnalyzing.modelInstallBytes`) for the speaker models, which serve
    /// telling speakers apart and recognising saved voices.
    public init(missing: [ModelPart], speakersInstallBytes: Int64, speakersOnly: Bool = false) {
        let speakers = missing.contains(.speakers) || missing.contains(.voices)
        self.init(missing: missing, requiredFreeBytes: (missing.contains(.speech) ? Self.speechInstallBytes : 0)
                  + (speakers ? speakersInstallBytes : 0), speakersOnly: speakersOnly)
    }

    /// What the model download screen installs. The speech model counts unless it is ready or cannot be used for the
    /// language. The speaker models count when they are not ready and either a note's job tells speakers apart
    /// (`identifySpeakers`) or there is no note. A Settings row requests only its own install group, whatever the
    /// Speakers switch says; a standalone entry without a requested part includes all missing parts. A note's speakers-only job (Identify speakers) needs the speaker
    /// models alone.
    ///
    /// `catalog` is what the catalog still has to install (`ModelPlan.of(root:)`): it gives each part's download, and
    /// on a Parakeet device (`recognizer`) the free space too. Without it a part shows no size.
    public static func plan(speech: ModelPartStatus, speakers: ModelPartStatus, forNote: Bool, identifySpeakers: Bool,
                            speakersOnly: Bool = false, speakersInstallBytes: Int64, speechInstallBytes: Int64 = Self.speechInstallBytes,
                            recognizer: SpeechRecognizer = .appleSpeech, catalog: ModelPlan? = nil,
                            requestedPart: ModelPart? = nil, root: URL? = nil) -> ModelDownloadPlan {
        var missing: [ModelPart] = []
        // A standalone row requests its own install group. Diarization and voice recognition
        // share the speaker bundle, as the Settings voices row says.
        let requested = forNote ? nil : requestedPart
        if speech != .ready, speech != .unsupported, !speakersOnly,
           requested == nil || requested == .speech { missing.append(.speech) }
        if speakers != .ready, !forNote || identifySpeakers || speakersOnly,
           requested == nil || requested != .speech { missing.append(.speakers) }
        var plan = ModelDownloadPlan(missing: missing, requiredFreeBytes:
            (missing.contains(.speech) ? speechInstallBytes : 0) + (missing.contains(.speakers) ? speakersInstallBytes : 0),
            speakersOnly: speakersOnly, recognizer: recognizer)
        guard let catalog else { return plan }
        let downloadedSpeech = recognizer == .cohereNano || recognizer == .parakeet
        // The catalog's items of each missing part; the speakers row stands for both speaker models.
        func items(_ part: ModelPart) -> [ModelPlan.Item] {
            catalog.missing.filter { part == .speakers ? SpeakerModels.parts.contains($0.part) : $0.part == part }
        }
        func remainingFor(_ models: [ModelDescriptor]) -> Int64 {
            guard let root else { return models.reduce(0) { $0 + $1.downloadBytes } }
            return models.reduce(0) { $0 + $1.remainingDownloadBytes(in: root) }
        }
        for part in plan.missing where part != .speech || downloadedSpeech {
            if part == .speech {
                plan.downloadBytes[part] = fullDownloadBytes(.speech, recognizer: recognizer)
                // Keep the advertised model size on its row. The transfer also includes a missing
                // best-effort detector when the installer requests it, less any reusable staged bytes.
                let primary = recognizer == .parakeet ? ModelCatalog.parakeet : ModelCatalog.cohereNano
                let models = items(part).flatMap(\.models)
                plan.remainingBytes[part] = remainingFor(models.isEmpty ? [primary] : models)
                continue
            }
            let found = items(part)
            let models = found.isEmpty ? Self.models(of: part) : found.flatMap(\.models)
            plan.downloadBytes[part] = models.reduce(0) { $0 + $1.downloadBytes }
            plan.remainingBytes[part] = remainingFor(models)
        }
        if downloadedSpeech, plan.missing.contains(.speech) {
            let all = plan.missing.flatMap(items)
            if !all.isEmpty { plan.requiredFreeBytes = ModelPlan(all).requiredFreeBytes }
        }
        plan.displayParts = []
        plan.displayBytes = [:]
        for part in plan.missing {
            if part == .speakers {
                let found = items(part)
                let parts = found.isEmpty ? [.speakers, .voices] : ModelPart.allCases.filter { p in found.contains { $0.part == p } }
                for p in parts {
                    plan.displayParts.append(p)
                    let models = found.isEmpty ? p.models : found.filter { $0.part == p }.flatMap(\.models)
                    plan.displayBytes[p] = models.reduce(0) { $0 + $1.downloadBytes }
                }
            } else {
                plan.displayParts.append(part)
                plan.displayBytes[part] = plan.downloadBytes[part]
            }
        }
        return plan
    }

    /// Every model of what a row stands for: the speakers row is the diarizer and CAM++.
    private static func models(of part: ModelPart) -> [ModelDescriptor] {
        part == .speakers ? ModelPart.speakers.models + ModelPart.voices.models : part.models
    }

    /// The download a part shows when nothing of it is installed: Ultra's for speech ("443 MB", D16; the speech
    /// detector has no row of its own), the diarizer and CAM++ for the speakers row (Settings shows the voices row as
    /// coming with it).
    public static func fullDownloadBytes(_ part: ModelPart, recognizer: SpeechRecognizer = .cohereNano) -> Int64 {
        if part == .speech {
            return recognizer == .parakeet ? ModelCatalog.parakeet.downloadBytes : ModelCatalog.cohereNano.downloadBytes
        }
        return models(of: part == .voices ? .speakers : part).reduce(0) { $0 + $1.downloadBytes }
    }

    /// Rounded-up decimal transfer size (D-1662): rounds the remaining compressed byte total up once with decimal
    /// units (e.g., 389,507,830 B -> 390 MB; 27,138,478 B -> 28 MB).
    public enum TransferSize: Hashable, Sendable {
        case kilobytes(Int64)
        case megabytes(Int64)
        case gigabyteTenths(Int64)

        public init(bytes: Int64) {
            let b = max(0, bytes)
            if b == 0 { self = .kilobytes(0); return }
            if b < 1_000_000 {
                let kb = (b + 999) / 1_000
                if kb < 1000 { self = .kilobytes(max(1, kb)); return }
            }
            let mb = (b + 999_999) / 1_000_000
            if mb >= 1000 {
                self = .gigabyteTenths((b + 99_999_999) / 100_000_000)
            } else {
                self = .megabytes(mb)
            }
        }
    }

    public var totalTransferSize: TransferSize? { totalDownloadBytes.map(TransferSize.init(bytes:)) }

    public var remainingTransferSize: TransferSize? { remainingDownloadBytes.map(TransferSize.init(bytes:)) }

    public var isEmpty: Bool { missing.isEmpty }

    /// Sum of the advertised model sizes. The remaining transfer shown on the consent screen uses `remainingDownloadBytes`.
    public var totalDownloadBytes: Int64? {
        guard !missing.isEmpty, missing.allSatisfy({ downloadBytes[$0] != nil }) else { return nil }
        return missing.reduce(0) { $0 + (downloadBytes[$1] ?? 0) }
    }

    /// Compressed bytes still needed across missing parts after subtracting reusable partial downloads; nil when a part
    /// has unknown transfer size (Apple Speech).
    public var remainingDownloadBytes: Int64? {
        guard !missing.isEmpty, missing.allSatisfy({ remainingBytes[$0] != nil || downloadBytes[$0] != nil }) else {
            return nil
        }
        return missing.reduce(0) { $0 + (remainingBytes[$1] ?? downloadBytes[$1] ?? 0) }
    }

    /// iOS does not tell the speech assets' size before they are downloaded, so the space check uses an estimate for
    /// one language that covers the download and the installed copy.
    public static let speechInstallBytes: Int64 = 512 * 1024 * 1024
}

/// What the model download screen reads and changes. The app binds it to its stores; tests pass a fake.
@MainActor public protocol ModelDownloadPorts: AnyObject {
    /// The missing parts and the free space their install needs. With a note, the parts its job uses; without one
    /// a Settings row requests only its part (the voices row shares the speaker bundle); nil includes all missing parts.
    func plan(for noteID: UUID?, part: ModelPart?) async -> ModelDownloadPlan
    /// The language the recognizer is set to hear (`SettingsStore.speechLanguage`, BCP 47) on a device that keeps
    /// Apple Speech; nil where the recognizer hears the language itself (Parakeet).
    func speechLanguage() -> String?
    func speechLanguage(for noteID: UUID?) async -> String?
    /// Free bytes where the models go.
    func usableBytes() async -> Int64
    /// Agrees to downloading `parts`.
    func recordConsent(for parts: [ModelPart])
    /// "Not now — keep the audio" for a plan with the speech model: no automatic transcription asks again.
    func recordDeclined()
    /// Declining a standalone Settings download for `part` turns the corresponding speaker switch back off.
    func recordDeclined(part: ModelPart)
    /// Puts the note in the queue again with its job's kind.
    @discardableResult func transcribe(_ noteID: UUID) async -> TranscribeOutcome
    /// Downloads `parts` on their own, without a note.
    func downloadModels(_ parts: [ModelPart])
    /// Asks for notifications once (`NoticeCenter.askNotificationsOnce`) and waits for the answer; a denial blocks
    /// nothing.
    func askNotificationsOnce() async
}

extension ModelDownloadPorts {
    public func plan(for noteID: UUID?) async -> ModelDownloadPlan { await plan(for: noteID, part: nil) }
    public func speechLanguage(for noteID: UUID?) async -> String? { speechLanguage() }
    public func recordDeclined(part: ModelPart) {}
}

/// The model download screen ("Transcribe on this device"). With a note it offers "Download and transcribe" (for a
/// speakers-only job "Download and identify speakers"), without one a standalone "Download".
///
/// - The plan is read when the screen opens. When nothing is missing (a stale entry) the screen closes itself, putting
///   its note in the queue first.
/// - Download checks the free space first; when it is short the screen shows "Not enough storage" with Retry and
///   records no consent. Then notifications are asked for once, the consent is recorded, the note is queued (or the
///   standalone download starts), and the screen closes.
/// - "Not now — keep the audio" records the refusal of the speech model when the plan has it, and closes; declining
///   the speaker models alone refuses nothing for later transcriptions. Close only closes.
@MainActor @Observable
public final class ModelDownloadModel {
    public enum Effect: Hashable, Sendable {
        case close
        /// "Model credits and file details" (technical page).
        case openLicenses
        /// "What can I download?" (offline model guide).
        case openGuide
    }

    public let noteID: UUID?
    /// A standalone Settings row's requested part; note jobs retain their own pinned plan.
    public let part: ModelPart?
    /// True only when opened by turning on a speaker switch in Settings, so "Not now" turns that switch back off.
    public let declineTurnsOff: Bool
    /// Nil until it is read, and when nothing is missing (the screen is never shown without parts).
    public private(set) var plan: ModelDownloadPlan?
    /// The primary button shows its spinner.
    public private(set) var busy = false
    /// The bytes the "Not enough storage" banner asks for; nil without that banner.
    public private(set) var noSpaceBytes: Int64?
    /// The speech language the line under the parts names (D59 (2): "Zirmeto recognises speech in …, change it in
    /// Settings › Speech language"): read with the plan, on a device that keeps Apple Speech, for a plan that
    /// transcribes. Nil on a Parakeet device, which hears the language, and for a speakers-only job, which recognises
    /// no speech.
    public private(set) var speechLanguage: String?

    @ObservationIgnored private let ports: any ModelDownloadPorts
    @ObservationIgnored public var onEffect: (Effect) -> Void = { _ in }
    @ObservationIgnored private var closing = false

    public init(noteID: UUID?, ports: any ModelDownloadPorts, part: ModelPart? = nil, declineTurnsOff: Bool = false) {
        self.noteID = noteID
        self.part = noteID == nil ? part : nil
        self.declineTurnsOff = noteID == nil && part != nil && declineTurnsOff
        self.ports = ports
    }

    /// "Download and transcribe" with a note, else "Download".
    public var withNote: Bool { noteID != nil }

    /// "Download and identify speakers": the note's job is speakers-only.
    public var identifiesSpeakers: Bool { withNote && plan?.speakersOnly == true }

    /// Reads the plan once the screen is shown.
    public func load() async {
        let plan = await ports.plan(for: noteID, part: part)
        guard !closing, !Task.isCancelled else { return }
        if plan.isEmpty { await closeStale(); return }
        if plan.speakersOnly || (!withNote && !plan.missing.contains(.speech)) { speechLanguage = nil }
        else { speechLanguage = await ports.speechLanguage(for: noteID) }
        guard !closing, !Task.isCancelled else { return }
        self.plan = plan
    }

    /// Download, and Retry in the no-space banner.
    public func download() async {
        guard !busy, !closing else { return }
        busy = true
        let plan = await ports.plan(for: noteID, part: part)
        guard !closing, !Task.isCancelled else { return }
        if plan.isEmpty { await closeStale(); return }
        self.plan = plan
        let usable = await ports.usableBytes()
        guard !closing, !Task.isCancelled else { return }
        guard usable >= plan.requiredFreeBytes else {
            noSpaceBytes = plan.requiredFreeBytes
            busy = false
            return
        }
        noSpaceBytes = nil
        await ports.askNotificationsOnce()
        guard !closing, !Task.isCancelled else { return }
        ports.recordConsent(for: plan.missing)
        if let noteID { await ports.transcribe(noteID) } else { ports.downloadModels(plan.missing) }
        close()
    }

    public func notNow() {
        guard !busy, !closing else { return }
        if plan?.missing.contains(.speech) == true { ports.recordDeclined() }
        if declineTurnsOff, noteID == nil, let part { ports.recordDeclined(part: part) }
        close()
    }

    public func openSources() { if !busy, !closing { onEffect(.openLicenses) } }

    public func openGuide() { if !busy, !closing { onEffect(.openGuide) } }

    /// The modal left while an asynchronous plan/space/permission lookup was pending.
    public func disappeared() { closing = true }

    public func close() {
        guard !closing else { return }
        closing = true
        onEffect(.close)
    }

    /// Nothing is missing: the note (when there is one) goes in the queue, and the screen goes.
    private func closeStale() async {
        guard !closing, !Task.isCancelled else { return }
        plan = nil
        if let noteID { await ports.transcribe(noteID) }
        close()
    }
}
