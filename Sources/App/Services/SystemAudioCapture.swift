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
    private var stream: SCStream?
    private var file: AVAudioFile?
    /// Where the open recording is written. Internal so tests can feed `write` without a stream.
    var fileURL: URL?
    /// Called when the stream itself stopped.
    var onError: ((Error) -> Void)?
    /// Called the first time a buffer can't be saved (full disk, I/O error).
    /// The stream is still running, so this is not `onError`.
    var onWriteFailure: ((Error) -> Void)?
    private var reportedWriteFailure = false
    private(set) var isRunning = false
    /// When true, the SCStream keeps running but incoming buffers are dropped,
    /// so the call track skips the paused span in step with the mic track.
    var isPaused = false
    /// Latest call-audio level (0...1), published from the stream's sample
    /// handler for the live meter. Read-only metering; it does not affect what
    /// is written.
    nonisolated let levelSource = LevelMeterSource()
    /// Level of the latest buffer that reached the file. Unlike `levelSource` it
    /// stays at zero while nothing is being saved.
    let writtenLevel = LevelMeterSource()
    /// Audio buffers delivered since the last `start`. Diagnostics only.
    private(set) var buffersReceived = 0
    /// Size of the open call recording on disk, nil when none is open.
    /// Diagnostics only.
    var bytesWritten: Int64? {
        guard stream != nil, let fileURL else { return nil }
        let size = try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber
        return size?.int64Value ?? 0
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
    var onDisruption: ((Error) -> Void)?

    func start(to url: URL) async throws {
        isDisrupted = false
        isPaused = false
        reportedWriteFailure = false
        buffersReceived = 0
        levelSource.reset()
        writtenLevel.reset()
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

        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        self.fileURL = url
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: DispatchQueue(label: "com.aletheia.systemaudio"))
            try await stream.startCapture()
        } catch {
            let e = error as NSError
            log.error("start: stream failed to start, error \(e.domain, privacy: .public) \(e.code, privacy: .public)")
            throw error
        }
        self.stream = stream
        isRunning = true
        log.info("start: stream started, \(config.sampleRate, privacy: .public) Hz, \(config.channelCount, privacy: .public) ch")
    }

    func stop() async {
        guard let stream else {
            // No stream ran, but a pause may still have been noted for it.
            isPaused = false
            return
        }
        try? await stream.stopCapture()
        if let fileURL {
            AudioCrashSafety.flushHeader(at: fileURL)
        }
        log.info("stop: \(self.buffersReceived, privacy: .public) buffers received, \(self.bytesWritten ?? 0, privacy: .public) bytes written")
        self.stream = nil
        self.file = nil
        self.fileURL = nil
        isRunning = false
        isPaused = false
        isDisrupted = false
        levelSource.reset()
        writtenLevel.reset()
    }

    func write(_ buffer: AVAudioPCMBuffer, level: Float?) {
        buffersReceived += 1
        if buffersReceived == 1 {
            log.info("first buffer: \(buffer.format.sampleRate, privacy: .public) Hz, \(buffer.format.channelCount, privacy: .public) ch")
        }
        guard !isPaused, let fileURL else { return }
        do {
            if file == nil {
                file = try AVAudioFile(forWriting: fileURL, settings: buffer.format.settings)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
                log.info("audio file created: \(buffer.format.sampleRate, privacy: .public) Hz, \(buffer.format.channelCount, privacy: .public) ch")
            }
            try file?.write(from: buffer)
            if let level { writtenLevel.publish(level) }
            AudioCrashSafety.flushHeader(at: fileURL)
        } catch {
            let e = error as NSError
            log.error("write failed, error \(e.domain, privacy: .public) \(e.code, privacy: .public)")
            guard !reportedWriteFailure else { return }
            reportedWriteFailure = true
            onWriteFailure?(error)
        }
    }
}

extension SystemAudioCapture: SCStreamOutput {
    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        guard outputType == .audio, sampleBuffer.isValid else { return }
        guard let pcmBuffer = sampleBuffer.asPCMBuffer else { return }
        let level = AudioLevel.level(of: pcmBuffer)
        if let level { levelSource.publish(level) }
        Task { @MainActor [weak self] in
            self?.write(pcmBuffer, level: level)
        }
    }
}

extension SystemAudioCapture: SCStreamDelegate {
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        let e = error as NSError
        log.error("stream stopped with error \(e.domain, privacy: .public) \(e.code, privacy: .public): \(e.localizedDescription)")
        Task { @MainActor [weak self] in
            self?.isDisrupted = true
            self?.isRunning = false
            self?.onError?(error)
            self?.onDisruption?(error)
        }
    }
}
