import Foundation
import Synchronization

/// Tracks active audio readers (playback, portable export, bulk archive export, share-audio copy) per note so
/// background post-transcription M4A compression never swaps or deletes `capture.caf` while a reader holds a
/// resolved source URL.
public final class AudioSourceLeases: Sendable {
    private let counts = Mutex<[UUID: Int]>([:])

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

    /// Acquires a reader lease for `noteID`. Call `token.release()` when the reader no longer needs the resolved URL.
    public func acquire(_ noteID: UUID) -> Token {
        counts.withLock { $0[noteID, default: 0] += 1 }
        return Token { [weak self] in
            self?.decrement(noteID)
        }
    }

    /// Runs `body` while holding a reader lease for `noteID`, inheriting the caller's actor isolation.
    public func withLease<T, E: Error>(
        _ noteID: UUID,
        isolation: isolated (any Actor)? = #isolation,
        _ body: () async throws(E) -> T
    ) async throws(E) -> T {
        let token = acquire(noteID)
        defer { token.release() }
        return try await body()
    }

    public func isLeased(_ noteID: UUID) -> Bool {
        counts.withLock { ($0[noteID] ?? 0) > 0 }
    }

    private func decrement(_ noteID: UUID) {
        counts.withLock { map in
            guard let current = map[noteID] else { return }
            if current <= 1 {
                map.removeValue(forKey: noteID)
            } else {
                map[noteID] = current - 1
            }
        }
    }
}
