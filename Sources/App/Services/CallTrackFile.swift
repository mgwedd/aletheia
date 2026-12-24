import AVFoundation
import os

// Diagnostics only: counts, formats and error domains/codes. Never paths, names or audio.
private let log = Logger(subsystem: "com.aletheia", category: "SystemAudioCapture")

/// The file the call track is written to, from the first stream that delivers
/// audio to the end of the recording. A stream opened after an earlier one ended
/// carries on in the same file.
///
/// Written on the stream's own queue, so disk work never holds up the window;
/// opened, paused and closed on the main actor. Every access takes the lock.
final class CallTrackFile: @unchecked Sendable {
    private struct State {
        var url: URL?
        var writer: MicFileWriter?
        /// The stream whose audio is wanted. Anything else is a stream that was
        /// given up on and hasn't stopped yet.
        var source: ObjectIdentifier?
        var isPaused = false
        var buffersReceived = 0
        var reportedFailure = false
    }

    private let lock = NSLock()
    private var state = State()
    private let timeline: CaptureTimeline
    /// Level of the latest buffer that reached the file.
    let writtenLevel = LevelMeterSource()

    init(timeline: CaptureTimeline = CaptureTimeline()) { self.timeline = timeline }

    @discardableResult
    private func withState<Result>(_ body: (inout State) -> Result) -> Result {
        lock.lock()
        defer { lock.unlock() }
        return body(&state)
    }

    var url: URL? { withState { $0.url } }
    /// Audio buffers delivered since the track was last opened.
    var buffersReceived: Int { withState { $0.buffersReceived } }
    var isPaused: Bool {
        get { withState { $0.isPaused } }
        set { withState { $0.isPaused = newValue } }
    }

    /// Begins a recording's call track. The file itself is created with the first audio.
    func open(at url: URL) {
        withState { $0 = State(url: url) }
        writtenLevel.reset()
    }

    func accept(from source: ObjectIdentifier?) { withState { $0.source = source } }
    func accepts(_ source: ObjectIdentifier) -> Bool { withState { $0.source == source } }

    /// Writes a buffer whose audio began at `start` on the host clock, after any
    /// silence needed to put it in the right place. Returns the error the first
    /// time audio can't be saved.
    @discardableResult
    func write(_ buffer: AVAudioPCMBuffer, level: Float?, start: TimeInterval? = nil) -> Error? {
        withState { state -> Error? in
            state.buffersReceived += 1
            if state.buffersReceived == 1 {
                log.info("first buffer: \(buffer.format.sampleRate, privacy: .public) Hz, \(buffer.format.channelCount, privacy: .public) ch")
            }
            guard let url = state.url else { return nil }
            guard !state.isPaused else {
                state.writer?.flushHeaderIfDue()
                return nil
            }
            do {
                let writer = try state.writer ?? Self.makeWriter(at: url, format: buffer.format)
                state.writer = writer
                try writer.write(buffer, at: start.map { timeline.offset(of: $0) })
                if let level { writtenLevel.publish(level) }
                return nil
            } catch {
                let e = error as NSError
                log.error("write failed, error \(e.domain, privacy: .public) \(e.code, privacy: .public)")
                guard !state.reportedFailure else { return nil }
                state.reportedFailure = true
                return error
            }
        }
    }

    private static func makeWriter(at url: URL, format: AVAudioFormat) throws -> MicFileWriter {
        let writer = try MicFileWriter(url: url, format: format)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        log.info("audio file created: \(format.sampleRate, privacy: .public) Hz, \(format.channelCount, privacy: .public) ch")
        return writer
    }

    /// Makes what was written so far readable, for a stream that has gone quiet.
    func flushHeader() { withState { $0.writer?.flushHeader() } }

    /// Ends the track. Audio that still arrives is dropped.
    func close() {
        withState {
            $0.writer?.flushHeader()
            $0.writer?.close()
            // The count is read by the diagnostics after the recording too.
            var closed = State()
            closed.buffersReceived = $0.buffersReceived
            $0 = closed
        }
        writtenLevel.reset()
    }
}
