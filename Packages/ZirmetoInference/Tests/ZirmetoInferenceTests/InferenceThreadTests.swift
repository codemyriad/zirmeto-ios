import Foundation
import Synchronization
import Testing
@testable import ZirmetoInference

struct InferenceThreadTests {
    private final class Leftover: NSObject, @unchecked Sendable {}

    private struct Seen: @unchecked Sendable {
        weak var leftover: Leftover?
    }

    /// The thread lives as long as the app: what one job autoreleases on it must not wait for the thread's end.
    @Test func whatOneBodyLeavesBehindIsGoneBeforeTheNextOne() async throws {
        let thread = InferenceThread(name: "test")
        let seen = Mutex(Seen())
        let there = try await thread.run {
            let leftover = Leftover()
            seen.withLock { $0.leftover = leftover }
            _ = Unmanaged.passRetained(leftover).autorelease()
            return seen.withLock { $0.leftover != nil }
        }
        #expect(there)
        #expect(try await thread.run { seen.withLock { $0.leftover == nil } })
    }
}
