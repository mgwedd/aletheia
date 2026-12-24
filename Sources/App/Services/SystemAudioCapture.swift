import AVFoundation
import CoreGraphics
import os
import ScreenCaptureKit

// Diagnostics only: counts, formats and error domains/codes. Never paths, names or audio.
private let log = Logger(subsystem: "com.aletheia", category: "SystemAudioCapture")

enum SystemAudioCaptureError: LocalizedError, Equatable {
    case permissionDenied
    case noDisplayAvailable

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Aletheia doesn't have permission to capture the call audio. Open System Settings > Privacy & Security > Screen & System Audio Recording and turn it on for Aletheia."
        case .noDisplayAvailable:
            return "Couldn't find a display to capture system audio from."
        }
    }
}

/// Allows the possibly-prompting `SCShareableContent` probe only after the user
/// has acted on call-audio permission (clicked Allow, or opened System Settings
/// to grant it). Without this, every background refresh and every app
/// re-activation re-ran the probe; with a permission macOS no longer recognizes
/// (for example one granted to an earlier ad-hoc-signed build) each probe showed
/// the system dialog again, and dismissing the dialog re-activated the app,
/// which probed again, in a loop.
///
/// One `arm()` buys one probe: `consume()` returns true once and then false
/// until armed again.
enum ScreenAccessProbeGate {
    private static let lock = NSLock()
    private static var armed = false

    static func arm() {
        lock.lock(); defer { lock.unlock() }
        armed = true
    }

    static func consume() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let wasArmed = armed
        armed = false
        return wasArmed
    }
}

/// Captures the *other side* of the video call — whatever is coming out of
/// the Mac's speakers/headphones during the session — using ScreenCaptureKit
/// in audio-only mode. It captures system audio, so it's app-agnostic: Zoom, a
/// browser (Tebra), FaceTime, or any other call all work the same way with no
/// per-app setup. This replaces the BlackHole virtual-audio-device
/// approach: no third-party kernel extension or Audio MIDI Setup routing is
/// needed, only a one-time system permission grant (the same "Screen &
/// System Audio Recording" permission macOS uses for screen recorders).
///
/// No video frames are captured or stored; the capture width/height is
/// clamped to the minimum ScreenCaptureKit allows, purely so the audio
/// stream can be opened.
@MainActor
final class SystemAudioCapture: NSObject {
    /// The stream being opened or running; nil once it ended.
    private var stream: SCStream?
    /// Goes up with each stream opened and each stop, so that a ScreenCaptureKit
    /// call that comes back late knows it is no longer wanted.
    private var attempt = 0
    /// Set when a stream ended before `startCapture()` had returned.
    private var stoppedWhileOpening: Error?
    /// The recording's call file, which outlives any one stream.
    nonisolated let track: CallTrackFile
    /// How long a stop waits for ScreenCaptureKit. Shorter than a quit is allowed
    /// to take, so a stream that won't stop can't cost the recording its place.
    static let stopLimit: TimeInterval = 2
    /// Called when a running stream ended by itself. The track stays open:
    /// `startStream()` carries on in the same file.
    var onError: ((Error) -> Void)?
    /// Called the first time a buffer can't be saved (full disk, I/O error).
    /// The stream is still running, so this is not `onError`.
    var onWriteFailure: ((Error) -> Void)?
    private(set) var isRunning = false
    /// When true, the SCStream keeps running but incoming buffers are dropped,
    /// so the call track skips the paused span in step with the mic track.
    var isPaused: Bool {
        get { track.isPaused }
        set { track.isPaused = newValue }
    }
    /// Latest call-audio level (0...1), published from the stream's sample
    /// handler for the live meter. Read-only metering; it does not affect what
    /// is written.
    nonisolated let levelSource = LevelMeterSource()
    /// Level of the latest buffer that reached the file. Unlike `levelSource` it
    /// stays at zero while nothing is being saved.
    var writtenLevel: LevelMeterSource { track.writtenLevel }
    /// Audio buffers delivered since the last `open`. Diagnostics only.
    var buffersReceived: Int { track.buffersReceived }
    /// Size of the open call recording on disk, nil when none is open.
    /// Diagnostics only.
    var bytesWritten: Int64? {
        guard let url = track.url else { return nil }
        let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber
        return size?.int64Value ?? (stream == nil ? nil : 0)
    }

    init(timeline: CaptureTimeline = CaptureTimeline()) {
        track = CallTrackFile(timeline: timeline)
        super.init()
    }

    /// Whether Screen Recording (which gates ScreenCaptureKit audio) is granted —
    /// checked *without* prompting. Using the CoreGraphics preflight instead of
    /// probing `SCShareableContent` is what stops the setup flow from re-showing
    /// the system permission dialog every time it re-runs its health checks. Safe
    /// to poll as often as we like.
    static func checkPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// The authoritative, live answer to "is Screen & System Audio Recording
    /// granted right now?" — used at the moments the user has just changed it
    /// (returning from System Settings, or right after the grant prompt).
    ///
    /// `CGPreflightScreenCaptureAccess()` is decided once per process launch and
    /// then cached, so on macOS 14/15 a grant made while the app is running keeps
    /// reading back as *denied* until relaunch — exactly the false negative that
    /// makes the setup row stay red after the toggle is on. Actually trying to
    /// read `SCShareableContent` reflects the current TCC state without a
    /// relaunch: it succeeds when access is granted and throws when it isn't.
    ///
    /// This can surface the one-time system prompt when the state is still
    /// undetermined, so it's called only on explicit/among-activation refreshes,
    /// never on the fast background poll (which stays on the non-prompting
    /// `checkPermission()`).
    static func verifyAccessGranted() async -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        do {
            _ = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            log.info("verifyAccessGranted: granted via SCShareableContent")
            return true
        } catch {
            let e = error as NSError
            log.error("verifyAccessGranted: denied, error \(e.domain, privacy: .public) \(e.code, privacy: .public)")
            return false
        }
    }

    /// Ask for Screen Recording access with a single, explicit system prompt.
    /// Only triggers the dialog when the state is undetermined; once the user has
    /// denied it, macOS won't re-prompt (this returns false and the UI sends them
    /// to System Settings instead). Because the app never poisons its own TCC
    /// state with a premature capture attempt, a grant takes effect for the
    /// running process — no relaunch required.
    ///
    /// `CGRequestScreenCaptureAccess()` is synchronous and blocks its calling
    /// thread until the user responds to the system dialog, which can take
    /// several seconds. Calling it on the main actor — as this used to —
    /// freezes the whole app for as long as the dialog is up (issue #110:
    /// "Grant appears to hang the wizard step"). `nonisolated` plus
    /// `Task.detached` moves the actual blocking call off the main thread;
    /// only the `Bool` result crosses back to the caller.
    /// - Returns: whether access is granted right after the request.
    @discardableResult
    nonisolated static func requestPermission() async -> Bool {
        ScreenAccessProbeGate.arm()
        return await Task.detached(priority: .userInitiated) {
            CGRequestScreenCaptureAccess()
        }.value
    }

    /// The display to capture from, fetched with the one call `start()` makes.
    /// ScreenCaptureKit reports missing access as `userDeclined`, which maps to
    /// the friendly permission error; other failures pass through unchanged.
    nonisolated static func firstDisplay<Display>(
        fetch: () async throws -> [Display]
    ) async throws -> Display {
        let displays: [Display]
        do {
            displays = try await fetch()
        } catch {
            if isAccessDenied(error) { throw SystemAudioCaptureError.permissionDenied }
            throw error
        }
        guard let first = displays.first else { throw SystemAudioCaptureError.noDisplayAvailable }
        return first
    }

    nonisolated static func isAccessDenied(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == SCStreamErrorDomain
            && nsError.code == SCStreamError.Code.userDeclined.rawValue
    }

    private(set) var isDisrupted = false

    /// Begins a recording's call track, with nothing running yet. A pause noted
    /// from here on applies to it, even before `startStream()` has finished.
    func open(at url: URL) throws {
        isDisrupted = false
        levelSource.reset()
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        track.open(at: url)
    }

    /// Opens a stream into the open track: the first one, or another after the
    /// last one ended. Throws `CancellationError` when `stop()` came first.
    func startStream() async throws {
        attempt += 1
        let current = attempt
        stoppedWhileOpening = nil
        // One ScreenCaptureKit call decides everything. This used to run a
        // separate `verifyAccessGranted()` probe first and then fetch the
        // displays, so on a build macOS doesn't recognize each Record click
        // asked for screen access twice. A declined or missing grant surfaces
        // as Aletheia's own message instead of a raw ScreenCaptureKit error.
        log.info("start: fetching displays")
        let display: SCDisplay
        do {
            display = try await Self.firstDisplay {
                try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true).displays
            }
        } catch {
            let e = error as NSError
            if let capture = error as? SystemAudioCaptureError, capture == .permissionDenied {
                log.error("start: permission denied")
            } else {
                log.error("start: display fetch failed, error \(e.domain, privacy: .public) \(e.code, privacy: .public)")
            }
            throw error
        }
        guard attempt == current else { throw CancellationError() }
        log.info("start: using display \(display.displayID, privacy: .public)")

        // `init(display:excludingWindows:)` with an empty window list is a
        // known ScreenCaptureKit gotcha that can make the stream silently
        // never start; excludingApplications with an empty list is the
        // documented-safe way to say "capture everything on this display".
        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.sampleRate = 48000
        config.channelCount = 2
        config.excludesCurrentProcessAudio = true
        // We only want audio; keep the video side of the stream as cheap as possible.
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.showsCursor = false

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        self.stream = stream
        track.accept(from: ObjectIdentifier(stream))
        do {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: DispatchQueue(label: "com.aletheia.systemaudio"))
            try await stream.startCapture()
        } catch {
            let e = error as NSError
            log.error("start: stream failed to start, error \(e.domain, privacy: .public) \(e.code, privacy: .public)")
            if attempt == current { self.stream = nil }
            throw error
        }
        guard attempt == current else {
            log.info("start: no longer wanted, stopping the stream")
            try? await stream.stopCapture()
            throw CancellationError()
        }
        if let stoppedWhileOpening {
            self.stream = nil
            throw stoppedWhileOpening
        }
        isRunning = true
        isDisrupted = false
        log.info("start: stream started, \(config.sampleRate, privacy: .public) Hz, \(config.channelCount, privacy: .public) ch")
    }

    /// Ends the track. Doesn't wait for a stream that is still being opened (it
    /// is stopped if it ever starts), nor for long on one that won't stop.
    func stop() async {
        attempt += 1
        let running = isRunning ? stream : nil
        stream = nil
        isRunning = false
        if let running {
            await BoundedWait.run(limit: Self.stopLimit) { _ = try? await running.stopCapture() }
        }
        log.info("stop: \(self.buffersReceived, privacy: .public) buffers received, \(self.bytesWritten ?? 0, privacy: .public) bytes written")
        track.close()
        isDisrupted = false
        levelSource.reset()
    }

    /// A stream reported that it ended. One that was stopped or replaced is old news.
    private func streamStopped(_ id: ObjectIdentifier, error: Error) {
        guard let stream, ObjectIdentifier(stream) == id else { return }
        guard isRunning else {
            stoppedWhileOpening = error
            return
        }
        self.stream = nil
        isRunning = false
        isDisrupted = true
        track.flushHeader()
        onError?(error)
    }
}

extension SystemAudioCapture: SCStreamOutput {
    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        let arrival = CaptureTimeline.now()
        guard outputType == .audio, sampleBuffer.isValid, track.accepts(ObjectIdentifier(stream)) else { return }
        guard let pcmBuffer = sampleBuffer.asPCMBuffer else { return }
        let level = AudioLevel.level(of: pcmBuffer)
        if let level { levelSource.publish(level) }
        let start = CaptureTimeline.startTime(
            stamp: sampleBuffer.presentationTimeStamp.seconds,
            arrival: arrival,
            duration: Double(pcmBuffer.frameLength) / pcmBuffer.format.sampleRate)
        guard let failure = track.write(pcmBuffer, level: level, start: start) else { return }
        Task { @MainActor [weak self] in self?.onWriteFailure?(failure) }
    }
}

extension SystemAudioCapture: SCStreamDelegate {
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        let e = error as NSError
        log.error("stream stopped with error \(e.domain, privacy: .public) \(e.code, privacy: .public): \(e.localizedDescription)")
        let id = ObjectIdentifier(stream)
        Task { @MainActor [weak self] in self?.streamStopped(id, error: error) }
    }
}
