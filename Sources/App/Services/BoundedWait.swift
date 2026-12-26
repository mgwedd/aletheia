import Foundation
import os

enum BoundedWait {
    /// Runs `work` and waits for it, but no longer than `limit` seconds. Work
    /// that takes longer is left to finish by itself. For system calls that may
    /// never return and can't be cancelled.
    static func run(limit: TimeInterval, _ work: @escaping @Sendable () async -> Void) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let isDone = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable () -> Void = {
                let isFirst = isDone.withLock { done -> Bool in
                    let first = !done
                    done = true
                    return first
                }
                if isFirst { continuation.resume() }
            }
            Task.detached {
                await work()
                finish()
            }
            Task.detached {
                try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
                finish()
            }
        }
    }
}
