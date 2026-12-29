import Foundation
import Synchronization
import ZirmetoNotebook

/// Scans a recording on a thread of its own while the calling thread decodes the passages the scan has closed, so the
/// native decoder stays on the one thread that uses it.
enum ScanThread {
    /// Returns what `scan` returned, once it is over. `scan` tells `onSpan` each passage it closes and the recording's
    /// duration, and calls `checkCancellation` often: that is how a cancel or a decoder's failure ends it early.
    ///
    /// `decode` gets the passages in order on the calling thread, until it returns false or the scan is over; what is
    /// left then is the caller's. This returns or throws only after the scan has ended. A scan's own failure wins.
    static func run<Scanned: Sendable>(
        scan: @escaping @Sendable (_ onSpan: (CohereFinal.Span, TimeInterval) -> Void,
                                   _ checkCancellation: () throws -> Void) throws -> Scanned,
        decode: (CohereFinal.Span, TimeInterval) throws -> Bool,
        cancel: CancelFlag
    ) throws -> Scanned {
        let handoff = Handoff<Scanned>(), decoderFailed = CancelFlag()
        let thread = Thread {
            let outcome: Result<Scanned, any Error> = Result {
                try scan({ span, duration in handoff.add(span, duration) }, {
                    try cancel.check()
                    try decoderFailed.check()
                })
            }
            handoff.finish(outcome)
        }
        thread.name = "Zirmeto speech scan"
        thread.qualityOfService = .userInitiated
        // As `InferenceThread`: the native detector's frames are deep.
        thread.stackSize = 8 << 20
        thread.start()

        var failure: (any Error)?
        do {
            while let next = handoff.next(), try decode(next.span, next.duration) {}
        } catch {
            failure = error
            decoderFailed.set()
        }
        switch handoff.outcome() {
        case .success(let scanned):
            if let failure { throw failure }
            return scanned
        case .failure(let error):
            // A scan that was only told to end has no failure of its own.
            if error is CancellationError, let failure { throw failure }
            throw error
        }
    }

    /// What the scan has closed and how it ended. The semaphore counts both, so the reader never polls.
    private final class Handoff<Scanned: Sendable>: Sendable {
        struct Closed: Sendable {
            let span: CohereFinal.Span
            let duration: TimeInterval
        }

        private struct State: Sendable {
            var closed: [Closed] = []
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
                guard state.outcome == nil, !state.closed.isEmpty else { return nil }
                return state.closed.removeFirst()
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
