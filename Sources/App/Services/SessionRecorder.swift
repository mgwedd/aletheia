import Foundation

enum RecordingState: Equatable {
    case idle
    case recording(startedAt: Date)
    case error(String)
}

/// A recording's start, end and pauses, as VoiceOver says them (`SpokenNotice`).
enum RecordingMoment: Equatable {
    case started, paused, resumed, stopped

    var spoken: String {
        switch self {
        case .started: return "Recording started"
        case .paused: return "Recording paused"
        case .resumed: return "Recording resumed"
        case .stopped: return "Recording stopped"
        }
    }
}

/// Pure duration logic, so the "did you forget to stop?" threshold is testable
/// without a running recorder.
enum RecordingLimit {
    /// A therapy hour runs ~50 min; past 90 the session was almost certainly
    /// meant to end and the mic is still open.
    static let reminderThreshold: TimeInterval = 90 * 60

    /// The alert raised when the threshold passes.
    enum Alert {
        static let title = "Still recording"
        static let keep = "Keep Recording"
        static let stop = "Stop Now"
    }

    static func shouldRemind(elapsed: TimeInterval, threshold: TimeInterval = reminderThreshold) -> Bool {
        elapsed >= threshold
    }
}

/// One recording at a time: why a new one can't begin, or nil when it can.
enum RecordingStartPolicy {
    static func refusal(isRecording: Bool, isStarting: Bool, activePatientName: String?) -> String? {
        if isRecording {
            let whose = activePatientName.map { "\($0)'s session" } ?? "Another session"
            return "\(whose) is still recording. Stop that recording before starting a new one."
        }
        if isStarting { return "A recording is already starting." }
        return nil
    }
}

/// Elapsed recording time that stops while paused: the time since start,
/// minus every paused span (including one still open).
struct RecordingClock: Equatable {
    private(set) var startedAt: Date
    private var pausedTotal: TimeInterval = 0
    private var pausedAt: Date?

    init(startedAt: Date) { self.startedAt = startedAt }

    mutating func pause(at now: Date) {
        if pausedAt == nil { pausedAt = now }
    }

    mutating func resume(at now: Date) {
        guard let pausedAt else { return }
        pausedTotal += max(0, now.timeIntervalSince(pausedAt))
        self.pausedAt = nil
    }

    func elapsed(at now: Date) -> TimeInterval {
        let end = pausedAt ?? now
        return max(0, end.timeIntervalSince(startedAt) - pausedTotal)
    }
}

/// Notices a track that never carries sound: the call's, and with a second one
/// the microphone's (muted, or the wrong input). System-audio capture can open
/// without error and still deliver only silence (the call is played by a
/// process the stream can't see, or the output route isn't the one captured),
/// so nothing else would tell the therapist the other side isn't being
/// recorded. Only "never heard anything" counts: a patient who is quiet for a
/// while mid-session must not trip it.
struct CallAudioWatch: Equatable {
    /// How long a recording may run, unpaused, before silence is flagged.
    static let defaultGrace: TimeInterval = 90
    /// Meter position (0...1, see `AudioLevel`) that counts as sound.
    static let audibleLevel: Float = 0.02
    /// Sound adding up to this is a call. Less may be a chime.
    static let callLength: TimeInterval = 30

    let grace: TimeInterval
    private(set) var heardSound = false
    /// Seconds of sound so far, pauses in the talk left out.
    private(set) var heard: TimeInterval = 0
    private(set) var listened: TimeInterval = 0

    init(grace: TimeInterval = CallAudioWatch.defaultGrace) { self.grace = grace }

    /// True once `grace` seconds have been listened to with no sound at all.
    var isSilent: Bool { !heardSound && listened >= grace }
    /// True once there has been enough sound to be a call.
    var heardCall: Bool { heard >= Self.callLength }

    /// Feed the latest raw level every poll; `dt` is the time it covers.
    mutating func observe(level: Float, dt: TimeInterval) {
        guard dt > 0 else { return }
        if level.isFinite, level > Self.audibleLevel {
            heardSound = true
            heard += dt
        } else if !heardSound {
            listened += dt
        }
    }

    mutating func reset() {
        heardSound = false
        heard = 0
        listened = 0
    }
}

/// The smoothed live input levels (0...1) shown on the recording panel. A
/// separate observable object, so the ~15 Hz updates redraw only the meters
/// rather than every view that observes the recorder.
@MainActor
final class RecordingLevels: ObservableObject {
    @Published fileprivate(set) var mic: Float = 0
    @Published fileprivate(set) var call: Float = 0
}

/// Coordinates the two audio captures (mic + call) that make up a session
/// recording. They're kept as two separate files rather than mixed down to
/// one, which has a nice side effect: the transcript can label lines by
/// source ("You" vs "Call audio") instead of a single blended track.
@MainActor
final class SessionRecorder: ObservableObject {
    /// Which session a recording is writing into. Held so a global control (the
    /// menu-bar item) can name what's recording and route back to it, and so a
    /// session view knows whether *it* is the one recording.
    struct ActiveRecording: Equatable {
        let sessionID: UUID
        let patientID: UUID
        let patientName: String
        let patientSlug: String
        let sessionFolder: String

        init(
            sessionID: UUID,
            patientID: UUID,
            patientName: String,
            patientSlug: String,
            sessionFolder: String
        ) {
            self.sessionID = sessionID
            self.patientID = patientID
            self.patientName = patientName
            self.patientSlug = patientSlug
            self.sessionFolder = sessionFolder
        }
    }

    @Published private(set) var state: RecordingState = .idle {
        didSet {
            switch (oldValue, state) {
            case (.recording, .recording): break
            case (_, .recording): onMoment?(.started)
            case (.recording, _): onMoment?(.stopped)
            default: break
            }
        }
    }
    /// True from the moment `start()` is accepted until it is recording or has
    /// failed: asking for permission and opening the captures takes a moment,
    /// and a second start in that window must not open them twice.
    @Published private(set) var isStarting = false
    /// Recording, or about to be.
    var isBusy: Bool { isRecording || isStarting }
    /// True while recording is paused (captures still running, buffers dropped).
    @Published private(set) var isPaused = false
    /// Drives the elapsed-time display; frozen while paused.
    private var clock: RecordingClock?
    /// The session currently being recorded, or nil when idle.
    @Published private(set) var active: ActiveRecording?
    /// Set once when a recording has run past `RecordingLimit.reminderThreshold`,
    /// so the UI can ask whether the therapist forgot to end the session. The
    /// view clears it when the user answers.
    @Published var longRunningReminder = false
    /// How long a recording runs before the reminder; tests shorten it.
    var reminderThreshold: TimeInterval = RecordingLimit.reminderThreshold
    /// True when the call track has stayed silent since the recording began (see
    /// `CallAudioWatch`), so the UI can say the other side isn't being captured.
    @Published private(set) var callAudioSilent = false
    private var callWatch = CallAudioWatch()
    private var micWatch = CallAudioWatch()
    /// Recordings in a row without call audio. The app gives it a saved count.
    var callAudioAbsence = CallAudioAbsence()
    /// Whether the current recording was at some point flagged as having no call
    /// audio. Stays true if a sound follows: `CallAudioWatch.heardCall` says
    /// whether that was a chime or a client who joined late.
    private var lackedCallAudio = false
    /// Called after a recording has been stopped and saved (not when sealing it
    /// failed), with the session it belonged to.
    var onStopped: ((ActiveRecording) -> Void)?
    /// Called as a recording starts, pauses, resumes and ends, whichever screen or
    /// menu did it and whatever ended it.
    var onMoment: ((RecordingMoment) -> Void)?
    /// Called once when a recording passes `RecordingLimit.reminderThreshold`,
    /// whatever screen (if any) is showing.
    var onLongRunning: ((ActiveRecording) -> Void)?
    /// Called when something the user must be told about happens outside the
    /// recording screen: a finished recording that couldn't be put in its session yet, or a
    /// microphone that couldn't be restarted. The app shows it as a banner.
    var onNotice: ((SecurityAlert) -> Void)?
    /// Called with a notice that no longer applies: sound was heard after all, or
    /// a new recording began.
    var onNoticeCleared: ((SecurityAlert) -> Void)?
    /// Called with a notice that must also reach someone whose main window isn't
    /// in front (they are in the call). The app posts a system notification.
    var onUrgentNotice: ((SecurityAlert) -> Void)?
    /// What has gone wrong with the current recording, for the menu bar panel.
    /// Each is raised once; dismissing the banner leaves it here. Kept after a
    /// stop, until the next recording begins.
    @Published private(set) var warnings: [SecurityAlert] = []
    /// Why call audio isn't being captured for the current recording (it never
    /// started, or stopped part-way), or nil when it's fine. Shown on the
    /// recording screen so a mic-only session is never a silent surprise.
    @Published private(set) var callAudioProblem: String?
    private var lastCallAudioStart = CallAudioDiagnostics.StartResult.notTried

    let recordingHealth = RecordingHealth()
    /// Live mic / call-audio levels for the meters; zero unless actively recording.
    let levels = RecordingLevels()
    /// The time both tracks are placed on; stands still while paused.
    private let timeline: CaptureTimeline
    private let mic: MicRecorder
    private let systemAudio: SystemAudioCapture
    /// Keeps Record from asking for call-audio access; only setup does.
    private var callAudioPolicy = CallAudioStartPolicy()
    /// Where it is remembered that call audio worked; tests use their own.
    var callAudioGrants = CallAudioGrantStore.standard
    /// How often a call stream that ended by itself is opened again.
    var callAudioRestarts = CallAudioRestartPolicy()
    /// The call stream being opened: the first one, or another after it ended.
    /// Recording doesn't wait for it, and Stop gives up on it.
    private(set) var callAudioTask: Task<Void, Never>?
    /// Says that call audio stopped, unless it is back before `callLossGrace` is over.
    private var callLossTask: Task<Void, Never>?
    /// How long call audio may be away before the therapist is told; tests shorten it.
    var callLossGrace: TimeInterval = 5
    private var reminderTask: Task<Void, Never>?
    private var levelTask: Task<Void, Never>?
    private var micSmoother = AudioLevelSmoother()
    private var callSmoother = AudioLevelSmoother()
    /// Meter refresh rate: polled on a timer, never per audio buffer.
    private static let levelPollInterval: TimeInterval = 1.0 / 15.0

    /// Seals the finished recordings when encryption is on. Captured at
    /// `start()` and applied in `stop()` so the audio never lands as plaintext
    /// on an encrypted folder (beyond the live-recording window, by design).
    private var protector: FileProtector = .passthrough
    private var micURL: URL?
    private var callURL: URL?

    /// Root directory for audio staging.
    var stagingDirectoryURL: URL
    private(set) var currentStagingDir: URL?
    private(set) var stagingMicURL: URL?
    private(set) var stagingCallURL: URL?
    /// The session whose staging folder is in use (from the start of `start()`
    /// until its files are finalized), for the launch sweep to skip.
    private(set) var stagingSessionID: UUID?

    static let alreadyRecordedMessage = "This session already has a recording. Start a new session to record more."

    /// Injected hook for testing recording start without real audio hardware.
    var audioCaptureStartOverride: ((_ stagingMicURL: URL, _ stagingCallURL: URL) async throws -> Void)?
    /// Injected hook for testing how the call stream opens, and reopens, without ScreenCaptureKit.
    var callStreamStartOverride: (() async throws -> Void)?

    init(stagingDirectoryURL: URL = Store.stagingDirectoryURL) {
        self.stagingDirectoryURL = stagingDirectoryURL
        let timeline = CaptureTimeline()
        self.timeline = timeline
        mic = MicRecorder(timeline: timeline)
        systemAudio = SystemAudioCapture(timeline: timeline)
        // Runs on the audio thread; hop to the main actor to raise the notice.
        mic.onRestartFailed = { [weak self] in
            Task { @MainActor [weak self] in self?.micRestartFailed() }
        }
    }

    /// The microphone changed mid-recording and capture couldn't be restarted.
    func micRestartFailed() {
        recordingHealth.recordWriteFailure("The microphone changed and couldn't be restarted.")
        raise(.microphoneRestartFailed)
    }

    /// The microphone's audio couldn't be written (full disk, I/O error).
    func micWriteFailed(_ message: String) {
        recordingHealth.recordWriteFailure(message)
        noteNotSaving()
    }

    /// The call's audio couldn't be written. The stream still runs, so this isn't
    /// a missing call track, and the microphone's file is likely failing too.
    func callAudioWriteFailed(_ error: Error) {
        recordingHealth.recordSystemAudioDisruption(error.localizedDescription)
        noteNotSaving()
    }

    private func noteNotSaving() {
        guard !warnings.contains(.recordingNotSaving) else { return }
        raise(.recordingNotSaving)
    }

    /// Call audio didn't start for this recording. `expected` is false on a Mac
    /// where it has never worked: someone who only sees clients in person may
    /// have left it off on purpose, so they get the banner and nothing more. The
    /// same goes once recordings without it have become usual (`CallAudioAbsence`).
    func callAudioDidNotStart(_ reason: String, expected: Bool) {
        recordingHealth.recordSystemAudioDisruption(reason)
        callAudioProblem = reason
        lackedCallAudio = true
        raise(.callAudioNotRecorded, urgent: expected && !callAudioAbsence.isUsual)
    }

    /// The call stream ended by itself. The microphone carries on; the stream is
    /// opened again, unless the user is the one who ended it.
    func callAudioStopped(_ error: Error) {
        recordingHealth.recordSystemAudioDisruption(error.localizedDescription)
        // One that never started isn't also reported as stopped. `isBusy`: the stream
        // can also end while the start is still finishing.
        guard isBusy, stopping == nil, !warnings.contains(.callAudioNotRecorded) else { return }
        callAudioRestarts.streamStopped(at: Date())
        callLossTask?.cancel()
        let grace = callLossGrace
        callLossTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(grace * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.callAudioLost(error)
        }
        callAudioTask?.cancel()
        callAudioTask = Task { [weak self] in
            guard let self else { return }
            await self.reopenCallStream(after: error)
        }
    }

    /// Tries again until a stream opens, the policy says to give up, or the recording is stopped.
    private func reopenCallStream(after error: Error) async {
        var latest = error
        while let delay = callAudioRestarts.nextDelay(after: latest) {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            do {
                try await openCallStream()
                guard !Task.isCancelled else { return }
                callAudioReturned()
                return
            } catch {
                guard !Task.isCancelled else { return }
                latest = error
            }
        }
        // Stopped before this got to say so: there is nothing left to warn about.
        guard !Task.isCancelled else { return }
        callAudioLost(latest)
    }

    private func openCallStream() async throws {
        if let callStreamStartOverride {
            try await callStreamStartOverride()
        } else {
            try await systemAudio.startStream()
        }
    }

    /// Call audio is gone, for good or for longer than a moment.
    private func callAudioLost(_ error: Error) {
        callLossTask?.cancel()
        callAudioProblem = error.localizedDescription
        if !warnings.contains(.callAudioStopped) { raise(.callAudioStopped) }
    }

    private func callAudioReturned() {
        callAudioRestarts.streamStarted(at: Date())
        callLossTask?.cancel()
        callAudioProblem = nil
        clear(.callAudioStopped)
    }

    /// Starts the call track of a recording that is already under way. Best
    /// effort: without it the recording carries on with the microphone.
    private func beginCallAudio(at url: URL) {
        let preflight = SystemAudioCapture.checkPermission()
        let expected = preflight || callAudioPolicy.worked || callAudioGrants.hasWorkedBefore
        guard callAudioPolicy.shouldAttempt(preflight: preflight, confirmedBefore: callAudioGrants.isConfirmed) else {
            lastCallAudioStart = .skipped
            callAudioDidNotStart(CallAudioStartPolicy.skippedMessage, expected: expected)
            return
        }
        do {
            try systemAudio.open(at: url)
        } catch {
            callAudioStartFailed(error, expected: expected)
            return
        }
        connectCallAudio(expected: expected)
    }

    /// Opens the first call stream without holding up the recording. Until it
    /// answers (the system may be asking for permission) nothing is said; if it
    /// never does, the silence watch reports that no call audio is heard.
    private func connectCallAudio(expected: Bool) {
        lastCallAudioStart = .starting
        callAudioTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.openCallStream()
                guard !Task.isCancelled else { return }
                self.callAudioPolicy.recordAttempt(succeeded: true)
                self.callAudioGrants.confirm()
                self.lastCallAudioStart = .started
                self.callAudioRestarts.streamStarted(at: Date())
            } catch {
                // One that Stop gave up on isn't counted: the next recording tries again.
                guard !Task.isCancelled else { return }
                self.callAudioStartFailed(error, expected: expected)
            }
        }
    }

    private func callAudioStartFailed(_ error: Error, expected: Bool) {
        callAudioPolicy.recordAttempt(succeeded: false)
        lastCallAudioStart = .failed(CallAudioDiagnostics.describe(error))
        if let captureError = error as? SystemAudioCaptureError, captureError == .permissionDenied {
            callAudioGrants.clear()
        }
        callAudioDidNotStart(error.localizedDescription, expected: expected)
    }

    /// Free space below which a recording might not fit: an hour with call
    /// audio is staged as about 2 GB.
    static let lowSpaceThreshold: Int64 = 3_000_000_000
    /// Free space on the volume holding a folder, or nil when it can't be read.
    var freeSpace: (URL) -> Int64? = { url in
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    /// Said as the recording begins, while there is still time to make room.
    func warnIfLowOnSpace() {
        // 0 is what a volume that doesn't report this answers.
        guard let free = freeSpace(stagingDirectoryURL), free > 0, free < Self.lowSpaceThreshold else { return }
        raise(.lowDiskSpace, urgent: false)
    }

    private func raise(_ alert: SecurityAlert, urgent: Bool = true) {
        if !warnings.contains(alert) { warnings.append(alert) }
        onNotice?(alert)
        if urgent { onUrgentNotice?(alert) }
    }

    private func clear(_ alert: SecurityAlert) {
        guard warnings.contains(alert) else { return }
        warnings.removeAll { $0 == alert }
        onNoticeCleared?(alert)
    }

    /// The Stop under way, so a second Stop (or the quit) waits for its seal
    /// instead of sealing the same files again.
    private var stopping: Task<Void, Never>?
    /// Set once the app has started quitting: the recording is still finalized,
    /// but `onStopped` doesn't fire, so no transcription starts on the way out.
    private var isQuitting = false

    /// Why a new recording may not start because of the license, or nil. Set by the app.
    var licenseRefusal: (() -> String?)?

    /// Why a new recording, made here or imported from a file, may not start, or nil.
    var newRecordingRefusal: String? { licenseRefusal?() }

    /// Files are open (recording, paused, stopped by a capture error, or
    /// still being finalized by a Stop).
    var hasOpenRecording: Bool { stagingMicURL != nil || micURL != nil }

    /// Why `start` would refuse right now (the license, or another recording
    /// in the way), or nil. Asked before the consent sheet, so a refused start
    /// saves no consent.
    func startRefusal() -> String? {
        if let refusal = licenseRefusal?() { return refusal }
        return RecordingStartPolicy.refusal(
            isRecording: isRecording, isStarting: isStarting, activePatientName: active?.patientName)
    }

    /// Starts recording. Returns nil once recording, or why it isn't: another
    /// recording is in the way (which is left untouched), or this one failed to
    /// start (also left in `state`).
    @discardableResult
    func start(micURL: URL, callURL: URL, context: ActiveRecording, protector: FileProtector = .passthrough) async -> String? {
        // A lapsed license stops a *new* recording only; stopping, transcribing and
        // reading what exists never ask. Unset (nil) allows everything.
        if let refusal = licenseRefusal?() { return refusal }
        if let refusal = RecordingStartPolicy.refusal(
            isRecording: isRecording, isStarting: isStarting, activePatientName: active?.patientName
        ) {
            return refusal
        }
        isStarting = true
        defer { isStarting = false }

        let stagingDir = stagingDirectoryURL.appendingPathComponent(context.sessionID.uuidString, isDirectory: true)
        let stageMic = stagingDir.appendingPathComponent("mic.caf")
        let stageCall = stagingDir.appendingPathComponent("call.caf")
        // Claimed before anything touches the folder, so the launch sweep leaves it alone.
        stagingSessionID = context.sessionID
        do {
            // An earlier recording of this session still staged (it couldn't be sealed then):
            // put it in place first, so this start can't overwrite or clear it.
            for (stage, dest) in [(stageMic, micURL), (stageCall, callURL)] {
                try protector.sealLargeFile(from: stage, to: dest)
                try? FileManager.default.removeItem(at: stage)
            }
            // A session holds one recording. Stopping a second one would replace it.
            if [micURL, callURL].contains(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                try? FileManager.default.removeItem(at: stagingDir)
                stagingSessionID = nil
                return Self.alreadyRecordedMessage
            }
            try PrivateStaging.ensurePrivateDirectory(stagingDir)
            try? PrivateStaging.ensureBackupExcludedRoot(stagingDirectoryURL)
        } catch {
            stagingSessionID = nil
            let message = "Couldn't prepare the recording folder: \(error.localizedDescription)"
            state = .error(message)
            return message
        }

        // Whatever went wrong last time isn't about this recording.
        for alert in warnings { clear(alert) }
        callAudioRestarts.reset()

        if let audioCaptureStartOverride {
            do {
                try await audioCaptureStartOverride(stageMic, stageCall)
                self.protector = protector
                self.currentStagingDir = stagingDir
                self.stagingMicURL = stageMic
                self.stagingCallURL = stageCall
                self.micURL = micURL
                self.callURL = callURL
                isPaused = false
                active = context
                let started = Date()
                clock = RecordingClock(startedAt: started)
                state = .recording(startedAt: started)
                startReminderTimer()
                if callStreamStartOverride != nil { connectCallAudio(expected: true) }
                return nil
            } catch {
                try? FileManager.default.removeItem(at: stagingDir)
                stagingSessionID = nil
                active = nil
                state = .error(error.localizedDescription)
                return error.localizedDescription
            }
        }

        let micGranted = await MicRecorder.requestPermission()
        guard micGranted else {
            stagingSessionID = nil
            let message = MicRecorderError.permissionDenied.localizedDescription
            state = .error(message)
            return message
        }

        systemAudio.onError = { [weak self] error in
            // For example DRM, a permission taken away or a display disconnected.
            self?.callAudioStopped(error)
        }
        systemAudio.onWriteFailure = { [weak self] error in self?.callAudioWriteFailed(error) }
        mic.onDisruption = { [weak self] message in self?.micWriteFailed(message) }

        recordingHealth.reset()
        callAudioProblem = nil
        lastCallAudioStart = .notTried
        timeline.reset()
        do {
            try mic.start(to: stageMic)
            self.protector = protector
            self.currentStagingDir = stagingDir
            self.stagingMicURL = stageMic
            self.stagingCallURL = stageCall
            self.micURL = micURL
            self.callURL = callURL
            isPaused = false
            active = context
            let started = Date()
            clock = RecordingClock(startedAt: started)
            state = .recording(startedAt: started)
            startReminderTimer()
            callWatch.reset()
            micWatch.reset()
            callAudioSilent = false
            startLevelPolling()
            // Only now: ScreenCaptureKit can take a while to answer, and the
            // recording must be running, and stoppable, in the meantime.
            beginCallAudio(at: stageCall)
            warnIfLowOnSpace()
            return nil
        } catch {
            mic.stop()
            try? FileManager.default.removeItem(at: stagingDir)
            stagingSessionID = nil
            active = nil
            state = .error(error.localizedDescription)
            return error.localizedDescription
        }
    }

    /// Pause both captures without ending the session. The mic and call streams
    /// keep running but stop writing, so the recording resumes as one continuous
    /// file with the paused span omitted (and not filled with silence later).
    func pause() {
        // Not once Stop has begun: the captures are going away, and a pause noted
        // now would outlive them.
        guard isRecording, !isPaused, stopping == nil else { return }
        timeline.pause()
        mic.isPaused = true
        systemAudio.isPaused = true
        isPaused = true
        clock?.pause(at: Date())
        resetLevels()
        onMoment?(.paused)
    }

    /// Resume writing after a `pause()`.
    func resume() {
        guard isRecording, isPaused else { return }
        timeline.resume()
        mic.isPaused = false
        systemAudio.isPaused = false
        isPaused = false
        clock?.resume(at: Date())
        onMoment?(.resumed)
    }

    func stop() async {
        // A second Stop while the first is still sealing waits for it rather
        // than sealing the same files again or reporting the recording twice.
        if let stopping {
            await stopping.value
            return
        }
        let task = Task { await self.finishRecording() }
        stopping = task
        await task.value
        stopping = nil
    }

    /// Quitting: waits out a start already under way, then stops and finalizes
    /// whatever is still open (a recording, one a capture error ended, or one a
    /// Stop is already sealing). Returns at once when nothing was recording.
    func shutDown() async {
        isQuitting = true
        while isStarting { try? await Task.sleep(nanoseconds: 20_000_000) }
        guard hasOpenRecording else { return }
        await stop()
    }

    private func finishRecording() async {
        reminderTask?.cancel()
        reminderTask = nil
        stopLevelPolling()
        noteWhetherItHadCallAudio()
        callWatch.reset()
        micWatch.reset()
        callAudioSilent = false
        callAudioTask?.cancel()
        callLossTask?.cancel()
        mic.stop()
        await systemAudio.stop()
        // After the stream is down, so a late stream error can't set it again.
        callAudioProblem = nil
        isPaused = false
        clock = nil
        let unfinished = await finalizeRecordings()
        let finished = active
        active = nil
        stagingSessionID = nil
        currentStagingDir = nil
        stagingMicURL = nil
        stagingCallURL = nil
        micURL = nil
        callURL = nil
        state = unfinished.map { .error($0.reason) } ?? .idle
        // The error state has no screen of its own, so tell the user here.
        if let unfinished { onNotice?(unfinished.notice) }
        if let finished, unfinished == nil, !isQuitting { onStopped?(finished) }
    }

    /// Finalizes recordings from staging to the session destination folder:
    /// sealed into place when encryption is on, moved when it's off. Runs off
    /// the main actor (chunked streaming, bounded memory). A recording that
    /// can't be put in place stays staged for the launch sweep; returns why, and
    /// the notice that says so.
    private func finalizeRecordings() async -> (reason: String, notice: SecurityAlert)? {
        let protector = self.protector
        let pairs: [(stage: URL, dest: URL)] = [
            (stagingMicURL, micURL),
            (stagingCallURL, callURL)
        ].compactMap { stage, dest in
            guard let stage, let dest else { return nil }
            return (stage, dest)
        }
        let stagingDir = self.currentStagingDir

        return await Task.detached(priority: .utility) { () -> (reason: String, notice: SecurityAlert)? in
            var unfinished: (reason: String, notice: SecurityAlert)?

            for pair in pairs {
                guard FileManager.default.fileExists(atPath: pair.stage.path) else { continue }
                // The session's folder is gone: keep the take staged, where the next launch finds it, rather
                // than put it in a new folder that isn't a session and that nothing lists.
                guard FileManager.default.fileExists(atPath: pair.dest.deletingLastPathComponent().path) else {
                    unfinished = (
                        reason: "The recording was kept, but its session's folder couldn't be found. If it's still missing the next time Aletheia opens, the recording is listed in Settings under Set-aside recordings.",
                        notice: SecurityAlert.recordingNotInSession)
                    continue
                }
                do {
                    try protector.sealLargeFile(from: pair.stage, to: pair.dest)
                    try? FileManager.default.removeItem(at: pair.stage)
                } catch {
                    // Never dropped, and never left as plaintext in the session folder:
                    // it stays in the private staging folder and the next launch seals it.
                    if protector.requiresProtection {
                        unfinished = (
                            reason: "The recording was kept but couldn't be encrypted yet (\(error.localizedDescription)). It's added to the session, encrypted, the next time Aletheia opens.",
                            notice: SecurityAlert.recordingEncryptionDeferred)
                    } else {
                        unfinished = (
                            reason: "The recording was kept but couldn't be added to its session yet (\(error.localizedDescription)). It's added the next time Aletheia opens.",
                            notice: SecurityAlert.recordingNotInSession)
                    }
                }
            }

            if let stagingDir, unfinished == nil {
                try? FileManager.default.removeItem(at: stagingDir)
            }

            return unfinished
        }.value
    }

    /// After the reminder threshold, flag that the session has likely been left
    /// recording. Fires once; `stop()` cancels it.
    private func startReminderTimer() {
        reminderTask?.cancel()
        longRunningReminder = false
        let threshold = reminderThreshold
        reminderTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(threshold * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            guard self.isRecording else { return }
            self.longRunningReminder = true
            if let active = self.active { self.onLongRunning?(active) }
        }
    }

    /// Starts the ~15 Hz poll that turns the recorders' latest raw levels into
    /// the smoothed values the meters show. `stop()` cancels it.
    private func startLevelPolling() {
        levelTask?.cancel()
        resetLevels()
        let interval = Self.levelPollInterval
        levelTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                self.updateLevels(dt: Float(interval))
            }
        }
    }

    private func stopLevelPolling() {
        levelTask?.cancel()
        levelTask = nil
        resetLevels()
    }

    /// Paused shows the meters at zero; otherwise smooths the latest raw levels
    /// and feeds both silence watches with the unpaused poll interval.
    func updateLevels(dt: Float, rawMicLevel: Float? = nil, rawCallLevel: Float? = nil) {
        guard isRecording else {
            // Recording ended some other way (e.g. a capture error): stop polling.
            stopLevelPolling()
            return
        }
        guard !isPaused else {
            resetLevels()
            return
        }
        let callTarget = rawCallLevel ?? systemAudio.levelSource.latest()
        // The watches go by what reached the files, so sound that moves a meter
        // but isn't being saved still counts as silence.
        callWatch.observe(level: rawCallLevel ?? systemAudio.writtenLevel.latest(), dt: TimeInterval(dt))
        micWatch.observe(level: rawMicLevel ?? mic.writtenLevel.latest(), dt: TimeInterval(dt))
        updateSilenceWarnings()
        let micValue = micSmoother.update(target: rawMicLevel ?? mic.levelSource.latest(), dt: dt)
        let callValue = callSmoother.update(target: callTarget, dt: dt)
        // Skip identical values (e.g. steady silence) so idle meters don't republish.
        if levels.mic != micValue { levels.mic = micValue }
        if levels.call != callValue { levels.call = callValue }
    }

    /// A recording too short to tell counts for neither.
    private func noteWhetherItHadCallAudio() {
        if lackedCallAudio, !callWatch.heardCall {
            callAudioAbsence.note(hadCallAudio: false)
        } else if callWatch.heardSound {
            callAudioAbsence.note(hadCallAudio: true)
        }
        lackedCallAudio = false
    }

    /// Raises or clears the two "nothing heard" notices, unless one that says
    /// more about the same track is already up.
    private func updateSilenceWarnings() {
        if callAudioSilent != callWatch.isSilent { callAudioSilent = callWatch.isSilent }
        let isSaving = !warnings.contains(.recordingNotSaving)
        let callIsSilent = callWatch.isSilent && callAudioProblem == nil && isSaving
        // Notified once: call audio that is picked up again and still silent is no news.
        setWarning(.callAudioSilent, callIsSilent, urgent: !callAudioAbsence.isUsual && !lackedCallAudio)
        if callIsSilent { lackedCallAudio = true }
        setWarning(
            .microphoneSilent,
            micWatch.isSilent && isSaving && !warnings.contains(.microphoneRestartFailed))
    }

    private func setWarning(_ alert: SecurityAlert, _ isOn: Bool, urgent: Bool = true) {
        guard warnings.contains(alert) != isOn else { return }
        if isOn { raise(alert, urgent: urgent) } else { clear(alert) }
    }

    /// Test seam: enters the `.recording` state without opening hardware audio
    /// devices so `updateLevels`, `pause`, `resume`, and `CallAudioWatch`
    /// wiring can be exercised deterministically.
    func beginSimulatedRecordingForTesting(
        startedAt: Date = Date(),
        grace: TimeInterval = CallAudioWatch.defaultGrace,
        stagingDir: URL? = nil,
        stagingMicURL: URL? = nil,
        stagingCallURL: URL? = nil,
        micURL: URL? = nil,
        callURL: URL? = nil,
        context: ActiveRecording? = nil,
        protector: FileProtector = .passthrough
    ) {
        self.currentStagingDir = stagingDir
        self.stagingMicURL = stagingMicURL
        self.stagingCallURL = stagingCallURL
        self.micURL = micURL
        self.callURL = callURL
        self.active = context
        self.protector = protector
        isPaused = false
        clock = RecordingClock(startedAt: startedAt)
        state = .recording(startedAt: startedAt)
        callWatch = CallAudioWatch(grace: grace)
        micWatch = CallAudioWatch(grace: grace)
        callAudioSilent = false
        resetLevels()
    }

    private func resetLevels() {
        micSmoother.reset()
        callSmoother.reset()
        if levels.mic != 0 { levels.mic = 0 }
        if levels.call != 0 { levels.call = 0 }
    }

    var isRecording: Bool {
        if case .recording = state { return true }
        return false
    }

    /// The current call-audio state for the debug panel and Doctor. Never prompts.
    func callAudioDiagnostics(grantStore: CallAudioGrantStore = .standard) -> CallAudioDiagnostics {
        let health = recordingHealth.snapshot
        return CallAudioDiagnostics(
            preflightGranted: SystemAudioCapture.checkPermission(),
            currentBuild: grantStore.build,
            confirmedBuild: grantStore.confirmedBuild,
            attemptedThisLaunch: callAudioPolicy.attempted,
            workedThisLaunch: callAudioPolicy.worked,
            lastStart: lastCallAudioStart,
            streamRunning: systemAudio.isRunning,
            streamDisrupted: systemAudio.isDisrupted,
            buffersReceived: systemAudio.buffersReceived,
            bytesWritten: systemAudio.bytesWritten,
            disruptions: health.systemAudioDisruptions,
            firstFailure: health.firstFailure
        )
    }

    /// Recorded time so far, not counting paused spans. 0 before `start` and
    /// after `stop`; after a capture error it keeps counting until `stop`.
    func elapsed(at now: Date = Date()) -> TimeInterval {
        clock?.elapsed(at: now) ?? 0
    }

    /// When the active recording began (for an elapsed-time display), or nil.
    var startedAt: Date? {
        if case .recording(let date) = state { return date }
        return nil
    }
}
