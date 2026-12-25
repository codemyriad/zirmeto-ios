import Foundation
import Observation
import Synchronization
import ZirmetoNotebook

/// The device's battery, read on the main actor.
@MainActor public protocol BatteryMonitoring: AnyObject {
    /// 0 to 100 and whether it is charging; nil when there is no reading (the simulator, say).
    func reading() -> (percent: Int, charging: Bool)?
}

/// The running job's progress, the one place the Note screen's card and the library rows read it from. The queue's
/// driver calls `begin` when a job starts, `apply` for each of its events in order, and `end` when it is over; in
/// between this ticks the job's `ProgressTracker` once a second.
@MainActor @Observable public final class JobProgress {
    public private(set) var noteID: UUID?
    public private(set) var phase: JobPhase = .starting

    @ObservationIgnored private var tracker = ProgressTracker()
    @ObservationIgnored private var stopping = false
    @ObservationIgnored private var pendingPhase: JobPhase = .starting
    @ObservationIgnored private var publishingPhase = false
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private let battery: (any BatteryMonitoring)?
    @ObservationIgnored private let latestReading = BatteryBox()
    @ObservationIgnored private let uptimeMs: @Sendable () -> Int64
    @ObservationIgnored private var finalizingSince: Int64?
    @ObservationIgnored private var currentModel: String?
    @ObservationIgnored private var startedAt: Int64?
    @ObservationIgnored private var startedDoneMs: Int64 = 0
    @ObservationIgnored private var latestTotalMs: Int64 = 0
    @ObservationIgnored private let onFinalization: (Int64) -> Void
    @ObservationIgnored private let onProcessingSpeed: (String, Int64, Int64) -> Void

    static let tickInterval = Duration.seconds(1)

    /// `onFinalization` gets the time from the end of the speaker analysis to the saved note, for the next estimate.
    /// `onProcessingSpeed` gets `(model, audioMs, elapsedMs)` on job completion for `processing.speed.<model>`.
    public init(battery: (any BatteryMonitoring)? = nil,
                uptimeMs: @escaping @Sendable () -> Int64 = TranscriptionJob.uptimeMs,
                onFinalization: @escaping (Int64) -> Void = { _ in },
                onProcessingSpeed: @escaping (String, Int64, Int64) -> Void = { _, _, _ in }) {
        self.battery = battery
        self.uptimeMs = uptimeMs
        self.onFinalization = onFinalization
        self.onProcessingSpeed = onProcessingSpeed
    }

    /// The progress of `id`'s job while it runs.
    public func phase(for id: UUID) -> JobPhase? { noteID == id ? phase : nil }

    /// What `id`'s library row shows while its job runs.
    public func processingPhase(for id: UUID) -> ProcessingPhase? { noteID == id ? processingPhase : nil }

    /// The bar of `id`'s library row, 0 to 1; nil while unknown or when it does not run.
    public func fraction(for id: UUID) -> Double? { noteID == id ? fraction : nil }

    public func begin(_ id: UUID, finalizationMs: Int64?, initialSpeed: Double? = nil, model: String? = nil) {
        end()
        noteID = id
        currentModel = model
        let box = latestReading
        tracker = ProgressTracker(finalizationMs: finalizationMs ?? 0, initialSpeed: initialSpeed) { elapsed in
            box.value.map { BatteryProjection.Reading(elapsedMs: elapsed, percent: $0.percent, charging: $0.charging) }
        }
        publish()
    }

    /// `receivedAt` preserves a producer's injected time across asynchronous queue delivery.
    public func apply(_ event: JobEvent, receivedAt: Int64? = nil) {
        guard noteID != nil else { return }
        let now = receivedAt ?? uptimeMs()
        switch event {
        case .started(let start):
            startedAt = now
            startedDoneMs = start.restored?.doneMs ?? 0
            latestTotalMs = start.totalMs
        case .reading(_, let totalMs):
            if let totalMs, totalMs > 0 { latestTotalMs = totalMs }
        case .windowDone(_, let totalMs, _):
            if totalMs > 0 { latestTotalMs = totalMs }
        case .stopping:
            stopping = true
        case .stageChanged(.matching, _, _), .stageChanged(.saving, _, _):
            if finalizingSince == nil { finalizingSince = now }
        case .ended(.done):
            if let since = finalizingSince { onFinalization(now - since) }
            if let model = currentModel, let since = startedAt {
                let audioMs = max(0, latestTotalMs - startedDoneMs)
                let elapsedMs = now - since
                if audioMs > 0, elapsedMs > 0 { onProcessingSpeed(model, audioMs, elapsedMs) }
            }
        default:
            break
        }
        if case .started = event { readBattery() }
        tracker.apply(event, at: now)
        publish()
        if tracker.isTicking { startTicking() } else { stopTicking() }
    }

    /// Publishes at once, without waiting for the next tick.
    public func refresh() {
        guard noteID != nil else { return }
        readBattery()
        tracker.tick(at: uptimeMs())
        publish()
    }

    public func end() {
        stopTicking()
        noteID = nil
        finalizingSince = nil
        currentModel = nil
        startedAt = nil
        startedDoneMs = 0
        latestTotalMs = 0
        stopping = false
        publishPhase(.starting)
    }

    /// What a library row shows for the running job.
    public var processingPhase: ProcessingPhase {
        switch phase {
        case .starting, .waitingForPrevious: return .starting
        case .downloading(let progress): return .downloading(progress.map { Double($0.percent) / 100 })
        case .stopping: return .stopping
        case .transcribing(let progress, _):
            if let download = progress.download {
                let fraction = Double(download.percent) / 100
                return download.part == .speech ? .downloading(fraction) : .preparingSpeakers(fraction)
            }
            switch progress.headline {
            case .starting, .waitingForPrevious, .readingAudio, .preparing, .findingWords: return .transcribing
            case .findingSpeakers: return .identifyingSpeakers
            case .matchingVoices: return .matching
            case .saving: return .saving
            }
        }
    }

    /// The bar of a library row, 0 to 1; nil while unknown.
    public var fraction: Double? {
        guard case .transcribing(let progress, _) = phase, let percent = progress.percent else { return nil }
        return Double(percent) / 100
    }

    private func publish() {
        // The admission flag is authoritative even before a willSet's outer phase assignment has committed.
        if stopping {
            let next: JobPhase = switch phase {
            case .stopping: phase
            case .transcribing(let progress, let draft): .stopping(StoppingProgress(progress: progress, draft: draft))
            default:
                if case .stopping = tracker.phase {
                    tracker.phase
                } else if case .transcribing(let progress, let draft) = tracker.phase {
                    .stopping(StoppingProgress(progress: progress, draft: draft))
                } else {
                    .stopping()
                }
            }
            publishPhase(next)
        } else {
            publishPhase(tracker.phase)
        }
    }

    private func publishPhase(_ next: JobPhase) {
        pendingPhase = next
        guard !publishingPhase else { return }
        publishingPhase = true
        defer { publishingPhase = false }
        while phase != pendingPhase {
            let next = pendingPhase
            phase = next
        }
    }

    private func readBattery() { latestReading.value = battery?.reading() }

    private func startTicking() {
        guard ticker == nil else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.tickInterval)
                guard !Task.isCancelled else { return }
                self?.refresh()
            }
        }
    }

    private func stopTicking() {
        ticker?.cancel()
        ticker = nil
    }
}

/// The latest battery reading, written on the main actor and read by the tracker's battery source.
private final class BatteryBox: Sendable {
    private let reading = Mutex<(percent: Int, charging: Bool)?>(nil)
    var value: (percent: Int, charging: Bool)? {
        get { reading.withLock { $0 } }
        set { reading.withLock { $0 = newValue } }
    }
}
