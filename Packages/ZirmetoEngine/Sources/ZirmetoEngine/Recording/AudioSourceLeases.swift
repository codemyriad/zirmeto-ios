import Foundation
import Synchronization

/// Per-note read/write lease coordinating audio readers (playback, portable export, bulk archive export,
/// share-audio copy) against background post-transcription M4A compression publication and `capture.caf` removal.
///
/// - Multiple readers may hold concurrent leases (`withLease` / `acquireReader`).
/// - Compression publication takes a non-blocking exclusive writer reservation (`tryAcquireWriter`): if any reader
///   or writer is active, it returns `nil` and skips the swap.
/// - While a writer reservation is active, new readers wait until publication finishes and then resolve the current
///   audio file (`audio.m4a`) without racing against `capture.caf` deletion.
public final class AudioSourceLeases: Sendable {
    private struct NoteState: Sendable {
        var readers: Int = 0
        var writerActive: Bool = false
        var waitingReaders: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex<[UUID: NoteState]>([:])

    public init() {}

    public final class Token: Sendable {
        private let releaseOnce: Mutex<(@Sendable () -> Void)?>

        fileprivate init(releaseOnce: @escaping @Sendable () -> Void) {
            self.releaseOnce = Mutex(releaseOnce)
        }

        public func release() {
            let fn = releaseOnce.withLock { current -> (@Sendable () -> Void)? in
                let f = current
                current = nil
                return f
            }
            fn?()
        }

        deinit {
            release()
        }
    }

    /// Acquires a reader lease for `noteID`, waiting if an exclusive writer reservation is currently publishing.
    public func acquireReader(_ noteID: UUID) async -> Token {
        while true {
            let acquired: Bool = state.withLock { map in
                if map[noteID]?.writerActive == true {
                    return false
                }
                map[noteID, default: NoteState()].readers += 1
                return true
            }
            if acquired {
                return Token { [weak self] in
                    self?.releaseReader(noteID)
                }
            }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeImmediately: Bool = state.withLock { map in
                    if map[noteID]?.writerActive == true {
                        map[noteID]?.waitingReaders.append(continuation)
                        return false
                    }
                    return true
                }
                if resumeImmediately {
                    continuation.resume()
                }
            }
        }
    }

    /// Attempts to acquire an exclusive writer reservation for `noteID` without blocking.
    /// Returns `nil` if any reader or another writer currently holds `noteID`.
    public func tryAcquireWriter(_ noteID: UUID) -> Token? {
        let acquired: Bool = state.withLock { map in
            let current = map[noteID] ?? NoteState()
            guard current.readers == 0, !current.writerActive else { return false }
            var next = current
            next.writerActive = true
            map[noteID] = next
            return true
        }
        guard acquired else { return nil }
        return Token { [weak self] in
            self?.releaseWriter(noteID)
        }
    }

    /// Runs `body` while holding a reader lease for `noteID`, waiting for any in-flight writer publication first
    /// and inheriting the caller's actor isolation.
    public func withLease<T, E: Error>(
        _ noteID: UUID,
        isolation: isolated (any Actor)? = #isolation,
        _ body: () async throws(E) -> T
    ) async throws(E) -> T {
        let token = await acquireReader(noteID)
        defer { token.release() }
        return try await body()
    }

    public func isLeased(_ noteID: UUID) -> Bool {
        state.withLock { map in
            guard let entry = map[noteID] else { return false }
            return entry.readers > 0 || entry.writerActive
        }
    }

    public func waitingReaderCount(for noteID: UUID) -> Int {
        state.withLock { $0[noteID]?.waitingReaders.count ?? 0 }
    }

    private func releaseReader(_ noteID: UUID) {
        state.withLock { map in
            guard var entry = map[noteID] else { return }
            entry.readers = max(0, entry.readers - 1)
            if entry.readers == 0 && !entry.writerActive && entry.waitingReaders.isEmpty {
                map.removeValue(forKey: noteID)
            } else {
                map[noteID] = entry
            }
        }
    }

    private func releaseWriter(_ noteID: UUID) {
        let waiters: [CheckedContinuation<Void, Never>] = state.withLock { map in
            guard var entry = map[noteID] else { return [] }
            entry.writerActive = false
            let pending = entry.waitingReaders
            entry.waitingReaders.removeAll(keepingCapacity: false)
            if entry.readers == 0 {
                map.removeValue(forKey: noteID)
            } else {
                map[noteID] = entry
            }
            return pending
        }
        for waiter in waiters {
            waiter.resume()
        }
    }
}
