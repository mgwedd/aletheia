import Foundation

/// Counts failed unlock attempts and says when there have been too many in a
/// short time. Pure value type: the caller passes the clock.
struct FailedUnlockMonitor: Equatable {
    static let defaultThreshold = 3
    static let defaultWindow: TimeInterval = 5 * 60

    let threshold: Int
    let window: TimeInterval
    private var failures: [Date] = []

    init(threshold: Int = defaultThreshold, window: TimeInterval = defaultWindow) {
        self.threshold = threshold
        self.window = window
    }

    /// Notes one failed attempt. Returns true when it is the `threshold`-th
    /// within `window`; the count then starts over, so a long run of failures
    /// raises one alert per `threshold` attempts, not one per attempt.
    mutating func recordFailure(at date: Date) -> Bool {
        failures.removeAll { date.timeIntervalSince($0) > window }
        failures.append(date)
        guard failures.count >= threshold else { return false }
        failures.removeAll()
        return true
    }

    /// A good unlock ends the run.
    mutating func recordSuccess() { failures.removeAll() }
}

/// A condition the user should hear about, shown as a banner in the main window.
enum SecurityAlert: Equatable, Identifiable {
    case repeatedUnlockFailures(attempts: Int, minutes: Int)
    case auditLogBroken(entry: Int64)
    case recordingEncryptionDeferred
    case recordingNotInSession
    case microphoneRestartFailed
    case microphoneSilent
    case callAudioNotRecorded
    case callAudioStopped
    case callAudioSilent
    case recordingNotSaving
    case lowDiskSpace

    var id: String {
        switch self {
        case .repeatedUnlockFailures: return "repeatedUnlockFailures"
        case .auditLogBroken: return "auditLogBroken"
        case .recordingEncryptionDeferred: return "recordingEncryptionDeferred"
        case .recordingNotInSession: return "recordingNotInSession"
        case .microphoneRestartFailed: return "microphoneRestartFailed"
        case .microphoneSilent: return "microphoneSilent"
        case .callAudioNotRecorded: return "callAudioNotRecorded"
        case .callAudioStopped: return "callAudioStopped"
        case .callAudioSilent: return "callAudioSilent"
        case .recordingNotSaving: return "recordingNotSaving"
        case .lowDiskSpace: return "lowDiskSpace"
        }
    }

    var message: String {
        switch self {
        case let .repeatedUnlockFailures(attempts, minutes):
            return "There were \(attempts) failed unlock attempts within \(minutes) minutes. If that wasn't you, change your Mac's login password."
        case let .auditLogBroken(entry):
            return "The activity log doesn't pass its integrity check (it first breaks at entry #\(entry)). It may have been edited or damaged. Open Settings > Security to review it."
        case .recordingEncryptionDeferred:
            return "Your recording was saved, but it couldn't be encrypted yet. Aletheia will encrypt it and add it to the session the next time it opens."
        case .recordingNotInSession:
            return "Your recording was kept on this Mac, but it couldn't be added to its session. Check that the disk with your data folder is connected and isn't full. Aletheia will try again the next time it opens."
        case .microphoneRestartFailed:
            return "The microphone changed during the recording and Aletheia couldn't restart it, so the microphone is no longer being recorded. Stop the recording, check your microphone, and start again."
        case .microphoneSilent:
            return "Nothing has been heard from your microphone in this recording. Check that it isn't muted and is the input chosen in System Settings > Sound."
        case .callAudioNotRecorded:
            return "Call audio isn't being recorded, only your microphone. If your client is on a call, stop the recording, allow Call audio capture in Settings > Setup Assistant, and record in a new session. In person, you can ignore this."
        case .callAudioStopped:
            return "Call audio stopped during the recording, so only your microphone is being recorded now. If your client is on a call, stop the recording and record the rest in a new session."
        case .callAudioSilent:
            return "No call audio has been heard in this recording. If your client is on a call, make sure it plays through this Mac. In person, you can ignore this."
        case .recordingNotSaving:
            return "Some of this recording couldn't be saved, and the rest may not be either. The disk may be full. Stop the recording to keep what was saved, free up space, and record the rest in a new session."
        case .lowDiskSpace:
            return "This Mac is low on storage, so a long recording may not fit. An hour takes about 2 GB. Free up some space before the session goes on much longer."
        }
    }
}
