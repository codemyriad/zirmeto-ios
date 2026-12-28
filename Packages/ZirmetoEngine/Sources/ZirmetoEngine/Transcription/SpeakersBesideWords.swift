import Foundation
import Synchronization

/// When a finished file's speakers are told apart while its words are still being decoded. The recognizer says first
/// that it leaves the processor free (`Transcribing.leavesProcessorFree`). Otherwise the speakers follow the words.
public enum SpeakersBesideWords {
    /// The memory that lets Cohere load and pass its check before every window with the diarizer loaded too.
    public static let beforeStartBytes = CohereMemory.beforeLoadBytes + CohereMemory.beforeWindowBytes
        + SpeakerMemory.beforeDiarizerBytes

    /// Whether `availableBytes`, read before either model loads, holds both; nil (the system does not tell) always
    /// does, as in the other memory checks.
    public static func fits(availableBytes: Int64?) -> Bool {
        SpeakerMemory.allows(availableBytes: availableBytes, beforeStartBytes)
    }

    /// Whether the device has power, heat and cores to spare for both at once.
    public static func allows(lowPower: Bool, thermal: ProcessInfo.ThermalState, activeProcessors: Int) -> Bool {
        guard !lowPower, activeProcessors >= 4 else { return false }
        return thermal == .nominal || thermal == .fair
    }

    /// `allows` for this device now.
    @Sendable public static func deviceAllows() -> Bool {
        let info = ProcessInfo.processInfo
        return allows(lowPower: info.isLowPowerModeEnabled, thermal: info.thermalState,
                      activeProcessors: info.activeProcessorCount)
    }
}

/// The diarizer's pass over one job's file beside its words. The job holds the native budget from before the pass
/// starts until `finish` or `cancel` has returned: only then is the diarizer gone.
struct SpeakerPass: Sendable {
    private struct State {
        var fraction = 0.0
        /// Set once the words are done.
        var report: (@Sendable (Double) -> Void)?
        /// Set once the words turn out to need the processor.
        var held = false
    }

    private final class Shared: Sendable {
        let state = Mutex(State())
    }

    private let shared: Shared
    private let task: Task<HeardSpeakers?, Never>
    private let watch: Task<Void, Never>

    /// Starts the pass; a stop asked of the job cancels it. Beside the words it runs only while `mayRun`: a phone
    /// that gets hot goes back to one model at a time, and the pass goes on from its window after the words.
    init(analyzer: any SpeakerAnalyzing, url: URL, stop: StopSignal, mayRun: @escaping @Sendable () -> Bool) {
        let shared = Shared()
        let task = Task { () -> HeardSpeakers? in
            // A failure leaves the speakers to the step after the words.
            try? await analyzer.listen(url: url, mayRun: {
                let (wordsDone, held) = shared.state.withLock { ($0.report != nil, $0.held) }
                return wordsDone || (!held && mayRun())
            }, progress: { fraction in
                shared.state.withLock {
                    $0.fraction = fraction
                    $0.report?(fraction)
                }
            })
        }
        self.shared = shared
        self.task = task
        watch = StopWatch.start(stop) { _ in task.cancel() }
    }

    /// The words need the processor after all: the pass waits at its next window until they are done.
    func hold() {
        shared.state.withLock { $0.held = true }
    }

    /// The words are done: `report` gets the fraction heard so far and then every new one. Returns once the pass is
    /// over; nil when it failed or was stopped.
    func finish(report: @escaping @Sendable (Double) -> Void) async -> HeardSpeakers? {
        shared.state.withLock {
            $0.report = report
            report($0.fraction)
        }
        let heard = await task.value
        watch.cancel()
        return heard
    }

    /// Stops the pass and returns once it is over; not nil when it had already heard everything, which `finish` still
    /// gives.
    @discardableResult func cancel() async -> HeardSpeakers? {
        task.cancel()
        let heard = await task.value
        watch.cancel()
        return heard
    }
}
