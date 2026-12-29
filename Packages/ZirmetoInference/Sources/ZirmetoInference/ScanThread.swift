import Foundation
import Synchronization
import ZirmetoNotebook

/// Scans a recording on a thread of its own while the calling thread decodes the passages the scan has closed, so the
/// native decoder stays on the one thread that uses it.
enum ScanThread {
    /// Returns or throws what `scan` did, and only once it is over. `scan` tells `onSpan` each passage it closes and the
    /// recording's duration, and must itself end soon after a cancel.
    ///
    /// `decode` gets the passages in order on the calling thread, until it returns false or the scan is over; what is
    /// left then is the caller's. It cannot fail the run: a failure of the scan must come first.
    static func run<Scanned: Sendable>(
        scan: @escaping @Sendable (_ onSpan: (CohereFinal.Span, TimeInterval) -> Void) throws -> Scanned,
        decode: (CohereFinal.Span, TimeInterval) -> Bool
    ) throws -> Scanned {
        let handoff = Handoff<Scanned>()
        let thread = Thread {
            let outcome: Result<Scanned, any Error> = Result {
                try scan { span, duration in handoff.add(span, duration) }
            }
            handoff.finish(outcome)
        }
        thread.name = "Zirmeto speech scan"
        thread.qualityOfService = .userInitiated
        // As `InferenceThread`: the native detector's frames are deep.
        thread.stackSize = 8 << 20
        thread.start()

        while let next = handoff.next(), decode(next.span, next.duration) {}
        return try handoff.outcome().get()
    }

    /// What the scan has closed and how it ended. The semaphore counts both, so the reader never polls.
    private final class Handoff<Scanned: Sendable>: Sendable {
        struct Closed: Sendable {
            let span: CohereFinal.Span
            let duration: TimeInterval
        }

        private struct State: Sendable {
            /// Every passage so far. They stay until the end of the scan, whose result lists them all too: taking the
            /// first out would move all the others, on a long recording thousands for each passage.
            var closed: [Closed] = []
            var taken = 0
            var outcome: Result<Scanned, any Error>?
        }

        private let state = Mutex(State())
        private let changed = DispatchSemaphore(value: 0)

        func add(_ span: CohereFinal.Span, _ duration: TimeInterval) {
            state.withLock { $0.closed.append(Closed(span: span, duration: duration)) }
            changed.signal()
        }

        func finish(_ outcome: Result<Scanned, any Error>) {
            state.withLock { $0.outcome = outcome }
            changed.signal()
        }

        /// Waits for the next passage; nil once the scan is over.
        func next() -> Closed? {
            changed.wait()
            return state.withLock { state -> Closed? in
                guard state.outcome == nil, state.taken < state.closed.count else { return nil }
                defer { state.taken += 1 }
                return state.closed[state.taken]
            }
        }

        /// Waits for the end of the scan.
        func outcome() -> Result<Scanned, any Error> {
            while true {
                if let outcome = state.withLock({ $0.outcome }) { return outcome }
                changed.wait()
            }
        }
    }
}
