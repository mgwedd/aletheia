import Foundation
import ScreenCaptureKit

/// Whether, and how soon, to reopen a call stream that ended by itself during a
/// recording (a display unplugged, the Mac slept, the system service restarted).
///
/// Never when the user ended it: Stop Sharing in the macOS menu bar, or access
/// that was refused or taken away.
struct CallAudioRestartPolicy: Equatable {
    /// Seconds to wait before each try. A lid being closed or a display being
    /// swapped can take a while to settle, so the later ones are further apart.
    static let defaultDelays: [TimeInterval] = [1, 3, 10, 30, 60]
    /// A stream that ran this long was working, so the next stop starts over.
    static let settledAfter: TimeInterval = 60

    let delays: [TimeInterval]
    private(set) var tries = 0
    private var runningSince: Date?

    init(delays: [TimeInterval] = CallAudioRestartPolicy.defaultDelays) { self.delays = delays }

    static func wasEndedByUser(_ error: Error) -> Bool {
        if let error = error as? SystemAudioCaptureError { return error == .permissionDenied }
        let nsError = error as NSError
        guard nsError.domain == SCStreamErrorDomain else { return false }
        return nsError.code == SCStreamError.Code.userStopped.rawValue
            || nsError.code == SCStreamError.Code.userDeclined.rawValue
    }

    mutating func streamStarted(at now: Date) { runningSince = now }

    mutating func streamStopped(at now: Date) {
        if let runningSince, now.timeIntervalSince(runningSince) >= Self.settledAfter { tries = 0 }
        runningSince = nil
    }

    /// Seconds to wait before trying again after `error`, or nil to give up.
    mutating func nextDelay(after error: Error) -> TimeInterval? {
        guard !Self.wasEndedByUser(error), tries < delays.count else { return nil }
        tries += 1
        return delays[tries - 1]
    }

    /// A new recording gets all its tries.
    mutating func reset() { self = CallAudioRestartPolicy(delays: delays) }
}
