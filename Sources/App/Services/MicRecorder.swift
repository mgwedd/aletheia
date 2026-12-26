import AVFoundation

enum MicRecorderError: LocalizedError {
    case permissionDenied
    case alreadyRunning

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Aletheia doesn't have permission to use the microphone. Open System Settings > Privacy & Security > Microphone and turn it on for Aletheia."
        case .alreadyRunning:
            return "A recording is already in progress."
        }
    }
}

/// Captures the therapist's own microphone via an AVAudioEngine tap on the
/// input node and writes it straight to disk as linear PCM.
///
/// Deliberately not actor-isolated: the tap closure below runs on a
/// dedicated real-time audio thread, and hopping to another actor on every
/// buffer would risk dropped audio if that actor is busy. `writer` is only
/// ever touched from that one audio thread between `start()` and `stop()`.
final class MicRecorder {
    private let engine = AVAudioEngine()
    private var writer: MicFileWriter?
    private(set) var isRunning = false
    /// When true, the input tap keeps running but its buffers are dropped, so
    /// the file skips the paused span instead of stopping the engine (restarting
    /// AVAudioEngine mid-session risks glitches). Written on the main actor,
    /// read on the audio thread; a single Bool tolerates that racey read.
    var isPaused = false

    /// Write-health of the current recording: failed buffer writes and
    /// input-configuration changes. Populated from the audio thread, readable
    /// anywhere (lock-guarded).
    let health = RecordingHealth()

    /// Latest input level (0...1), published from the tap for the live meter.
    /// Read-only metering of the buffer the tap already receives; it does not
    /// affect what is written.
    let levelSource = LevelMeterSource()
    /// Level of the latest buffer that reached the file. Unlike `levelSource` it
    /// stays at zero while nothing is being saved.
    let writtenLevel = LevelMeterSource()

    /// Called once, on the main actor, the first time a buffer write fails — so a
    /// silent audio-write failure (full disk, I/O error) becomes a visible error
    /// instead of a truncated file discovered after the session. Mirrors
    /// `SystemAudioCapture.onWriteFailure`.
    var onDisruption: ((String) -> Void)?
    /// Whether `onDisruption` was called for this recording. Audio thread only while recording.
    private var reportedWriteFailure = false

    /// Called (on the thread that noticed) when the input changed mid-recording
    /// and the engine could not be restarted, so capture has stopped.
    var onRestartFailed: (() -> Void)?

    /// Observer for `AVAudioEngineConfigurationChange`, so an input-device swap or
    /// unplug mid-session is detected rather than silently ending capture.
    private var configObserver: NSObjectProtocol?
    var isWatchingConfiguration: Bool { configObserver != nil }
    /// Keeps an input change (handled on another thread) from putting the tap
    /// back while a stop is taking it down.
    private let changeLock = NSLock()

    static func requestPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    static var permissionStatus: AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    private var fileURL: URL?

    /// Shared with the call track, so a gap in this one is filled and the two stay in step.
    private let timeline: CaptureTimeline

    init(timeline: CaptureTimeline = CaptureTimeline()) { self.timeline = timeline }

    func start(to url: URL) throws {
        guard !isRunning else { throw MicRecorderError.alreadyRunning }
        guard Self.permissionStatus == .authorized else { throw MicRecorderError.permissionDenied }

        health.reset()
        levelSource.reset()
        writtenLevel.reset()
        isPaused = false
        reportedWriteFailure = false

        let dir = url.deletingLastPathComponent()
        try PrivateStaging.ensurePrivateDirectory(dir)

        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        writer = try MicFileWriter(url: url, format: format)
        self.fileURL = url
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        installTap(format: format)
        watchConfiguration()
        try beginCapture {
            engine.prepare()
            try engine.start()
        }
    }

    /// The last step of a start. When it fails, everything set up for it is taken
    /// down again, so the next start begins clean.
    func beginCapture(_ startEngine: () throws -> Void) throws {
        do {
            try startEngine()
            isRunning = true
        } catch {
            tearDown()
            throw error
        }
    }

    /// An input-device swap or unplug mid-session posts this; capture can
    /// silently stop when it does, so record it and attempt engine recovery.
    func watchConfiguration() {
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.health.recordConfigurationChange()
            // Never waits: a lock already held means the recording is being stopped.
            guard self.changeLock.try() else { return }
            defer { self.changeLock.unlock() }
            // The new input may deliver a different format than the tap was
            // installed with; reinstall so buffers match what the device now
            // produces (the writer converts them to the file's format).
            let current = self.engine.inputNode.outputFormat(forBus: 0)
            if self.isRunning, current.sampleRate > 0, current != self.tapFormat {
                self.installTap(format: current)
            }
            if self.isRunning && !self.engine.isRunning {
                self.restartCapture {
                    self.engine.prepare()
                    try self.engine.start()
                }
            }
        }
    }

    /// Runs the engine restart after an input change. A failure is recorded and
    /// reported through `onRestartFailed` every time, because the user needs to
    /// know capture has stopped.
    func restartCapture(_ restart: () throws -> Void) {
        do {
            try restart()
        } catch {
            health.recordWriteFailure(error.localizedDescription)
            onRestartFailed?()
        }
    }

    /// Format the tap is currently installed with.
    private var tapFormat: AVAudioFormat?

    private func installTap(format: AVAudioFormat) {
        tapFormat = format
        // Plain tap, deliberately without Apple voice processing (echo
        // cancellation): it suppresses the near-end speaker during double-talk,
        // which is exactly an interruption, and it changes the input format this
        // file was opened with. Speaker bleed is handled at the text level
        // instead (see SpeakerLeakageFilter); headphones avoid it entirely.
        // AVAudioEngine allows one tap per bus, so any earlier one goes first.
        engine.inputNode.removeTap(onBus: 0)
        engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, time in
            guard let self else { return }
            let arrival = CaptureTimeline.now()
            let level = AudioLevel.level(of: buffer)
            if let level { self.levelSource.publish(level) }
            guard !self.isPaused else {
                self.writer?.flushHeaderIfDue()
                return
            }
            let start = CaptureTimeline.startTime(
                stamp: time.isHostTimeValid ? AVAudioTime.seconds(forHostTime: time.hostTime) : nil,
                arrival: arrival,
                duration: Double(buffer.frameLength) / buffer.format.sampleRate)
            do {
                try self.writer?.write(buffer, at: self.timeline.offset(of: start))
                if let level { self.writtenLevel.publish(level) }
            } catch MicFileWriterError.closed {
                // The recording was stopped while this buffer was on its way.
            } catch {
                self.noteWriteFailure(error)
            }
        }
    }

    /// Surface a silent write failure once, on the main actor, so the therapist
    /// learns the recording stopped saving *during* the session — not from a
    /// truncated file afterwards.
    func noteWriteFailure(_ error: Error) {
        health.recordWriteFailure(error.localizedDescription)
        guard !reportedWriteFailure else { return }
        reportedWriteFailure = true
        let message = "The microphone recording may have stopped saving to disk: \(error.localizedDescription)"
        Task { @MainActor [weak self] in self?.onDisruption?(message) }
    }

    func stop() {
        guard isRunning else {
            isPaused = false
            return
        }
        changeLock.lock()
        defer { changeLock.unlock() }
        tearDown()
    }

    /// Undoes everything a start sets up, whether or not the engine ever ran.
    private func tearDown() {
        isRunning = false
        removeConfigObserver()
        if tapFormat != nil { engine.inputNode.removeTap(onBus: 0) }
        engine.stop()
        if let fileURL {
            AudioCrashSafety.flushHeader(at: fileURL)
        }
        writer?.close()
        writer = nil
        tapFormat = nil
        fileURL = nil
        isPaused = false
        levelSource.reset()
        writtenLevel.reset()
    }

    private func removeConfigObserver() {
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
    }

    deinit {
        removeConfigObserver()
    }
}
