import Synchronization

/// A warning releases the speech model and pauses optional indexing. When iOS reports normal pressure,
/// only live recognition may recheck its usual limits. Indexing still waits for the next activation.
public final class MemoryWarningState: Sendable {
    private enum Phase: Sendable { case clear, warned, recovered }
    private let phase = Mutex(Phase.clear)

    public init() {}

    public var isActive: Bool { phase.withLock { $0 == .warned } }
    public var pausesIndexing: Bool { phase.withLock { $0 != .clear } }

    public func receivedWarning() { phase.withLock { $0 = .warned } }

    /// True once per warning episode, so a normal event on its own never wakes the recorder.
    public func pressureReturnedToNormal() -> Bool {
        phase.withLock {
            guard $0 == .warned else { return false }
            $0 = .recovered
            return true
        }
    }

    public func becameActive() { phase.withLock { $0 = .clear } }
}
