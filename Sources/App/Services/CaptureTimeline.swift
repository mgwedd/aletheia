import AVFoundation
import os

/// Recording time, the clock both tracks share: seconds since the first audio
/// that was saved on either track, less every paused span. Times are seconds on
/// the Mac's host clock, which both captures stamp their buffers with. Pure, so
/// it is tested without audio hardware.
struct RecordingTimeline: Equatable, Sendable {
    private struct Pause: Equatable, Sendable {
        var start: TimeInterval
        var end: TimeInterval?
    }

    private var origin: TimeInterval?
    private var pauses: [Pause] = []

    mutating func pause(at time: TimeInterval) {
        guard pauses.last.map({ $0.end != nil }) ?? true else { return }
        pauses.append(Pause(start: time, end: nil))
    }

    mutating func resume(at time: TimeInterval) {
        guard let last = pauses.last, last.end == nil else { return }
        pauses[pauses.count - 1].end = max(time, last.start)
    }

    /// Where in the recording audio captured at `time` belongs. The first call
    /// sets zero.
    mutating func offset(of time: TimeInterval) -> TimeInterval {
        guard let origin else {
            self.origin = time
            return 0
        }
        guard time > origin else { return 0 }
        var paused: TimeInterval = 0
        for pause in pauses {
            paused += max(0, min(pause.end ?? time, time) - max(pause.start, origin))
        }
        return max(0, time - origin - paused)
    }
}

/// How much silence a track needs before its next buffer so that the buffer
/// lands where it belongs: for a late start, a stream that dropped out, or an
/// input that was away.
enum TrackPadding {
    /// Smaller gaps are left alone: buffer edges around a pause and tiny
    /// differences between the devices' clocks, not missing audio.
    static let tolerance: TimeInterval = 0.2

    /// Frames of silence to write when `written` frames are in the file and the
    /// next buffer belongs at `offset` seconds.
    static func frames(before offset: TimeInterval, written: Int64, sampleRate: Double) -> Int64 {
        guard offset.isFinite, sampleRate > 0 else { return 0 }
        let missing = Int64((offset * sampleRate).rounded()) - written
        // The start of a track is lined up exactly.
        let allowed = written == 0 ? 0 : Int64(tolerance * sampleRate)
        return missing > allowed ? missing : 0
    }
}

/// `RecordingTimeline` shared by the recorder and the two capture threads.
final class CaptureTimeline: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: RecordingTimeline())

    func reset() { state.withLock { $0 = RecordingTimeline() } }
    func pause(at time: TimeInterval = CaptureTimeline.now()) { state.withLock { $0.pause(at: time) } }
    func resume(at time: TimeInterval = CaptureTimeline.now()) { state.withLock { $0.resume(at: time) } }
    func offset(of time: TimeInterval) -> TimeInterval { state.withLock { $0.offset(of: time) } }

    /// The host clock, in seconds.
    static func now() -> TimeInterval { AVAudioTime.seconds(forHostTime: mach_absolute_time()) }

    /// When a buffer's audio began: its own time stamp, or worked back from its
    /// arrival when the stamp is missing or clearly from some other clock.
    static func startTime(stamp: TimeInterval?, arrival: TimeInterval, duration: TimeInterval) -> TimeInterval {
        if let stamp, stamp.isFinite, stamp <= arrival + 1, arrival - stamp <= 60 { return stamp }
        return arrival - duration
    }
}
