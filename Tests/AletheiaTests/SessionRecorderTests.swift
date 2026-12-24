import Combine
import CryptoKit
import ScreenCaptureKit
import XCTest
@testable import Aletheia

@MainActor
final class SessionRecorderTests: XCTestCase {
    func testIdleRecorderHasNoActiveRecording() {
        let recorder = SessionRecorder()
        XCTAssertFalse(recorder.isRecording)
        XCTAssertFalse(recorder.isPaused)
        XCTAssertNil(recorder.active)
        XCTAssertNil(recorder.startedAt)
    }

    func testIdleRecorderIsNotBusy() {
        let recorder = SessionRecorder()
        XCTAssertFalse(recorder.isStarting)
        XCTAssertFalse(recorder.isBusy)
    }

    func testStartIsAllowedOnlyWhenNothingIsRecordingOrStarting() {
        XCTAssertNil(RecordingStartPolicy.refusal(isRecording: false, isStarting: false, activePatientName: nil))
        XCTAssertEqual(
            RecordingStartPolicy.refusal(isRecording: true, isStarting: false, activePatientName: "Jane Doe"),
            "Jane Doe's session is still recording. Stop that recording before starting a new one."
        )
        XCTAssertEqual(
            RecordingStartPolicy.refusal(isRecording: true, isStarting: false, activePatientName: nil),
            "Another session is still recording. Stop that recording before starting a new one."
        )
        XCTAssertEqual(
            RecordingStartPolicy.refusal(isRecording: false, isStarting: true, activePatientName: nil),
            "A recording is already starting."
        )
    }

    func testStoppingAnIdleRecorderDoesNotReportAFinishedRecording() async {
        let recorder = SessionRecorder()
        var finished: [SessionRecorder.ActiveRecording] = []
        recorder.onStopped = { finished.append($0) }
        await recorder.stop()
        // Nothing was recorded, so nothing may be sent off for transcription.
        XCTAssertTrue(finished.isEmpty)
        XCTAssertFalse(recorder.isRecording)
    }

    func testPauseAndResumeAreNoOpsWhenNotRecording() {
        let recorder = SessionRecorder()
        // Guard clauses must keep pause/resume harmless before any recording.
        recorder.pause()
        XCTAssertFalse(recorder.isPaused)
        recorder.resume()
        XCTAssertFalse(recorder.isPaused)
    }

    func testClockStopsWhilePausedAndContinuesAfterResume() {
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        var clock = RecordingClock(startedAt: t0)
        XCTAssertEqual(clock.elapsed(at: t0.addingTimeInterval(30)), 30)

        clock.pause(at: t0.addingTimeInterval(30))
        // Frozen for as long as it stays paused.
        XCTAssertEqual(clock.elapsed(at: t0.addingTimeInterval(30)), 30)
        XCTAssertEqual(clock.elapsed(at: t0.addingTimeInterval(500)), 30)

        clock.resume(at: t0.addingTimeInterval(530))
        XCTAssertEqual(clock.elapsed(at: t0.addingTimeInterval(530)), 30)
        XCTAssertEqual(clock.elapsed(at: t0.addingTimeInterval(550)), 50)
    }

    func testClockHandlesRepeatedPausesAndStrayCalls() {
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        var clock = RecordingClock(startedAt: t0)
        clock.resume(at: t0.addingTimeInterval(5))  // not paused: ignored
        clock.pause(at: t0.addingTimeInterval(10))
        clock.pause(at: t0.addingTimeInterval(20))  // already paused: keeps the first
        clock.resume(at: t0.addingTimeInterval(40))
        clock.pause(at: t0.addingTimeInterval(50))
        clock.resume(at: t0.addingTimeInterval(60))
        // 70 s since start, minus paused 30 s and 10 s.
        XCTAssertEqual(clock.elapsed(at: t0.addingTimeInterval(70)), 30)
    }

    func testIdleRecorderReportsNoElapsedTime() {
        XCTAssertEqual(SessionRecorder().elapsed(), 0)
    }

    func testStartWritesIntoStagingAndFinishLeavesNoStagingFile() async throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("RecorderStagingTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let stagingRoot = tempRoot.appendingPathComponent("Staging", isDirectory: true)
        let destFolder = tempRoot.appendingPathComponent("DestinationSession", isDirectory: true)
        try FileManager.default.createDirectory(at: destFolder, withIntermediateDirectories: true)

        let sessionID = UUID()
        let destMic = destFolder.appendingPathComponent("mic.caf")
        let destCall = destFolder.appendingPathComponent("call.caf")

        let key = SymmetricKey(size: .bits256)
        let protector = FileProtector(key: key)
        let recorder = SessionRecorder(stagingDirectoryURL: stagingRoot)

        let sampleAudio = Data("Audio buffer payload for staging test".utf8)
        recorder.audioCaptureStartOverride = { stagedMic, stagedCall in
            try sampleAudio.write(to: stagedMic)
            try sampleAudio.write(to: stagedCall)
        }

        let context = SessionRecorder.ActiveRecording(
            sessionID: sessionID,
            patientID: UUID(),
            patientName: "Jane Doe",
            patientSlug: "jane-doe",
            sessionFolder: "2026-10-21_Session"
        )

        let startError = await recorder.start(
            micURL: destMic,
            callURL: destCall,
            context: context,
            protector: protector
        )
        XCTAssertNil(startError)
        XCTAssertTrue(recorder.isRecording)

        let sessionStagingDir = stagingRoot.appendingPathComponent(sessionID.uuidString, isDirectory: true)
        let stagedMic = sessionStagingDir.appendingPathComponent("mic.caf")
        let stagedCall = sessionStagingDir.appendingPathComponent("call.caf")

        // While recording: files exist in private staging, but not in destination session folder
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagedMic.path), "Mic audio must be written to staging")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagedCall.path), "Call audio must be written to staging")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destMic.path), "Mic audio must not exist in session folder during recording")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destCall.path), "Call audio must not exist in session folder during recording")

        // Stop recording
        await recorder.stop()
        XCTAssertFalse(recorder.isRecording)

        // After stopping: staging files and staging directory must be cleaned up
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedMic.path), "Staging mic file must be removed after stop")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedCall.path), "Staging call file must be removed after stop")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionStagingDir.path), "Session staging folder must be removed after stop")

        // Destination files must now exist and be encrypted with ChunkedCipher
        XCTAssertTrue(FileManager.default.fileExists(atPath: destMic.path), "Sealed mic file must exist in session folder")
        XCTAssertTrue(FileManager.default.fileExists(atPath: destCall.path), "Sealed call file must exist in session folder")
        XCTAssertTrue(ChunkedCipher.isEnvelope(fileAt: destMic))
        XCTAssertTrue(ChunkedCipher.isEnvelope(fileAt: destCall))

        // Decrypted content matches original
        let (decryptedMic, isTempMic) = try protector.decryptedCopyOfLargeFile(at: destMic)
        defer { if isTempMic { try? FileManager.default.removeItem(at: decryptedMic) } }
        XCTAssertEqual(try Data(contentsOf: decryptedMic), sampleAudio)
    }

    private func makeStagingRecorder() -> (SessionRecorder, URL, URL, URL) {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("RecorderKeep-\(UUID().uuidString)", isDirectory: true)
        let stagingRoot = tempRoot.appendingPathComponent("Staging", isDirectory: true)
        let dest = tempRoot.appendingPathComponent("Session", isDirectory: true)
        try? FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        let recorder = SessionRecorder(stagingDirectoryURL: stagingRoot)
        recorder.audioCaptureStartOverride = { mic, _ in try Data("live audio".utf8).write(to: mic) }
        return (recorder, tempRoot, stagingRoot, dest)
    }

    private func context(_ id: UUID) -> SessionRecorder.ActiveRecording {
        .init(sessionID: id, patientID: UUID(), patientName: "P", patientSlug: "p", sessionFolder: "s")
    }

    func testTheLongRecordingReminderFiresWhenCaptureStartsThroughTheOverride() async {
        let (recorder, tempRoot, _, dest) = makeStagingRecorder()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        recorder.reminderThreshold = 0.05
        let error = await recorder.start(
            micURL: dest.appendingPathComponent("mic.caf"), callURL: dest.appendingPathComponent("call.caf"),
            context: context(UUID()))
        XCTAssertNil(error)
        let deadline = Date().addingTimeInterval(5)
        while !recorder.longRunningReminder, Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(recorder.longRunningReminder)
        await recorder.stop()
    }

    func testTheStagingSessionIsClaimedWhileRecordingAndReleasedAfterStop() async {
        let (recorder, tempRoot, _, dest) = makeStagingRecorder()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let id = UUID()
        XCTAssertNil(recorder.stagingSessionID)
        let error = await recorder.start(
            micURL: dest.appendingPathComponent("mic.caf"), callURL: dest.appendingPathComponent("call.caf"),
            context: context(id))
        XCTAssertNil(error)
        XCTAssertEqual(recorder.stagingSessionID, id)
        await recorder.stop()
        XCTAssertNil(recorder.stagingSessionID)
    }

    func testAStopThatCannotSealKeepsTheRecordingStagedNotAsPlaintextInTheSession() async {
        let (recorder, tempRoot, stagingRoot, dest) = makeStagingRecorder()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let id = UUID()
        let destMic = dest.appendingPathComponent("mic.caf")
        // A protector whose key is gone by the time of the stop (the folder locked meanwhile).
        let key = ProtectionKey(SymmetricKey(size: .bits256))
        let protector = FileProtector(keyReference: key, requiresKey: true)
        _ = await recorder.start(
            micURL: destMic, callURL: dest.appendingPathComponent("call.caf"), context: context(id), protector: protector)
        key.revoke()

        await recorder.stop()

        let staged = stagingRoot.appendingPathComponent(id.uuidString).appendingPathComponent("mic.caf")
        XCTAssertEqual(try? Data(contentsOf: staged), Data("live audio".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destMic.path))
        guard case .error = recorder.state else { return XCTFail("The failure must be surfaced") }
        XCTAssertNil(recorder.stagingSessionID)
    }

    func testAStopThatCannotSealTellsTheUserItWillBeEncryptedNextLaunch() async {
        let (recorder, tempRoot, _, dest) = makeStagingRecorder()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        var notices: [SecurityAlert] = []
        recorder.onNotice = { notices.append($0) }
        let key = ProtectionKey(SymmetricKey(size: .bits256))
        _ = await recorder.start(
            micURL: dest.appendingPathComponent("mic.caf"), callURL: dest.appendingPathComponent("call.caf"),
            context: context(UUID()), protector: FileProtector(keyReference: key, requiresKey: true))
        key.revoke()

        await recorder.stop()

        XCTAssertEqual(notices, [.recordingEncryptionDeferred])
        XCTAssertTrue(SecurityAlert.recordingEncryptionDeferred.message.contains("saved"))
        XCTAssertTrue(SecurityAlert.recordingEncryptionDeferred.message.contains("next time it opens"))
    }

    func testAStopWithEncryptionOffNeverSaysTheRecordingWaitsToBeEncrypted() async {
        let (recorder, tempRoot, stagingRoot, dest) = makeStagingRecorder()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        var notices: [SecurityAlert] = []
        recorder.onNotice = { notices.append($0) }
        let id = UUID()
        _ = await recorder.start(
            micURL: dest.appendingPathComponent("mic.caf"), callURL: dest.appendingPathComponent("call.caf"),
            context: context(id))
        // Its disk was unplugged, say, so the session's folder is gone by the stop.
        try? FileManager.default.removeItem(at: dest)

        await recorder.stop()

        XCTAssertEqual(notices, [.recordingNotInSession])
        let staged = stagingRoot.appendingPathComponent(id.uuidString).appendingPathComponent("mic.caf")
        XCTAssertEqual(try? Data(contentsOf: staged), Data("live audio".utf8), "kept for the next launch")
    }

    func testAStopThatCannotWriteToTheSessionFolderSaysSoWithoutMentioningEncryption() async throws {
        let (recorder, tempRoot, _, dest) = makeStagingRecorder()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        var notices: [SecurityAlert] = []
        recorder.onNotice = { notices.append($0) }
        _ = await recorder.start(
            micURL: dest.appendingPathComponent("mic.caf"), callURL: dest.appendingPathComponent("call.caf"),
            context: context(UUID()))
        // Something else has taken the folder's place, so nothing can be put in it.
        try FileManager.default.removeItem(at: dest)
        try Data().write(to: dest)

        await recorder.stop()

        XCTAssertEqual(notices, [.recordingNotInSession])
        guard case .error(let reason) = recorder.state else { return XCTFail("The failure must be surfaced") }
        XCTAssertFalse(reason.contains("encrypt"), reason)
    }

    func testASuccessfulStopRaisesNoNotice() async {
        let (recorder, tempRoot, _, dest) = makeStagingRecorder()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        var notices: [SecurityAlert] = []
        recorder.onNotice = { notices.append($0) }
        _ = await recorder.start(
            micURL: dest.appendingPathComponent("mic.caf"), callURL: dest.appendingPathComponent("call.caf"),
            context: context(UUID()), protector: .passthrough)
        await recorder.stop()
        XCTAssertTrue(notices.isEmpty)
    }

    func testAMicrophoneThatCannotRestartRaisesANotice() {
        let recorder = SessionRecorder()
        var notices: [SecurityAlert] = []
        recorder.onNotice = { notices.append($0) }
        recorder.micRestartFailed()
        XCTAssertEqual(notices, [.microphoneRestartFailed])
        XCTAssertTrue(SecurityAlert.microphoneRestartFailed.message.contains("couldn't restart"))
    }

    func testAFailedMicRestartIsReportedEvenAfterAnEarlierWriteFailure() {
        struct Boom: Error {}
        let mic = MicRecorder()
        var reports = 0
        mic.onRestartFailed = { reports += 1 }
        mic.health.recordWriteFailure("earlier")
        mic.restartCapture { throw Boom() }
        mic.restartCapture { throw Boom() }
        XCTAssertEqual(reports, 2)
        mic.restartCapture { }
        XCTAssertEqual(reports, 2, "a restart that works reports nothing")
    }

    func testStartingAgainPutsAnEarlierStagedRecordingInPlaceFirst() async throws {
        let (recorder, tempRoot, stagingRoot, dest) = makeStagingRecorder()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let id = UUID()
        let destMic = dest.appendingPathComponent("mic.caf")
        let leftover = stagingRoot.appendingPathComponent(id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)
        try Data("earlier take".utf8).write(to: leftover.appendingPathComponent("mic.caf"))
        recorder.audioCaptureStartOverride = { _, _ in throw CancellationError() }

        let error = await recorder.start(micURL: destMic, callURL: dest.appendingPathComponent("call.caf"), context: context(id))

        XCTAssertNotNil(error)
        XCTAssertEqual(try Data(contentsOf: destMic), Data("earlier take".utf8), "A failed start must not clear an earlier recording")
    }

    func testASessionThatHasARecordingIsNotRecordedIntoAgain() async throws {
        for encrypted in [false, true] {
            let (recorder, tempRoot, stagingRoot, dest) = makeStagingRecorder()
            defer { try? FileManager.default.removeItem(at: tempRoot) }
            let protector: FileProtector = encrypted ? FileProtector(key: SymmetricKey(size: .bits256)) : .passthrough
            let id = UUID()
            let destMic = dest.appendingPathComponent("mic.caf")
            let leftover = stagingRoot.appendingPathComponent(id.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)
            try Data("earlier take".utf8).write(to: leftover.appendingPathComponent("mic.caf"))

            let refusal = await recorder.start(
                micURL: destMic, callURL: dest.appendingPathComponent("call.caf"), context: context(id), protector: protector)
            await recorder.stop()

            XCTAssertEqual(refusal, SessionRecorder.alreadyRecordedMessage)
            XCTAssertNil(recorder.stagingSessionID)
            XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.path), "nothing may stay behind unencrypted")
            let readable = try protector.decryptedCopyOfLargeFile(at: destMic)
            defer { if readable.isTemporary { try? FileManager.default.removeItem(at: readable.url) } }
            XCTAssertEqual(try Data(contentsOf: readable.url), Data("earlier take".utf8), "encrypted: \(encrypted)")
        }
    }

    func testPauseDoesNothingOnceStopHasBegun() async {
        let (recorder, tempRoot, _, dest) = makeStagingRecorder()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        _ = await recorder.start(
            micURL: dest.appendingPathComponent("mic.caf"), callURL: dest.appendingPathComponent("call.caf"),
            context: context(UUID()))
        // Stop publishes this first, while the recorder still counts as recording.
        var pausedDuringStop: Bool?
        let watcher = recorder.$callAudioSilent.dropFirst().sink { _ in
            recorder.pause()
            pausedDuringStop = recorder.isPaused
        }

        await recorder.stop()

        watcher.cancel()
        XCTAssertEqual(pausedDuringStop, false)
        XCTAssertFalse(recorder.isPaused)
    }

    // MARK: The microphone capture

    func testAPauseDoesNotOutliveAStopOfAnIdleMicrophone() {
        let mic = MicRecorder()
        mic.isPaused = true
        mic.stop()
        XCTAssertFalse(mic.isPaused)
    }

    func testAMicrophoneStartThatFailsLeavesNothingBehind() {
        struct Boom: Error {}
        let mic = MicRecorder()
        mic.watchConfiguration()
        XCTAssertTrue(mic.isWatchingConfiguration)
        XCTAssertThrowsError(try mic.beginCapture { throw Boom() })
        XCTAssertFalse(mic.isWatchingConfiguration)
        XCTAssertFalse(mic.isRunning)
    }

    func testAMicrophoneWriteFailureIsReportedOnceEvenAfterAFailedRestart() async {
        struct Boom: Error {}
        let mic = MicRecorder()
        var messages: [String] = []
        let reported = expectation(description: "reported")
        mic.onDisruption = { messages.append($0); reported.fulfill() }
        mic.restartCapture { throw Boom() }
        mic.noteWriteFailure(Boom())
        mic.noteWriteFailure(Boom())
        await fulfillment(of: [reported], timeout: 5)
        XCTAssertEqual(messages.count, 1)
    }

    // MARK: Telling the user while it can still be fixed

    private func watched(_ recorder: SessionRecorder) -> () -> (shown: [SecurityAlert], urgent: [SecurityAlert], cleared: [SecurityAlert]) {
        final class Seen { var shown: [SecurityAlert] = []; var urgent: [SecurityAlert] = []; var cleared: [SecurityAlert] = [] }
        let seen = Seen()
        recorder.onNotice = { seen.shown.append($0) }
        recorder.onUrgentNotice = { seen.urgent.append($0) }
        recorder.onNoticeCleared = { seen.cleared.append($0) }
        return { (seen.shown, seen.urgent, seen.cleared) }
    }

    func testASilentCallIsReportedOnceAndWithdrawnWhenItIsHeard() {
        let recorder = SessionRecorder()
        let seen = watched(recorder)
        recorder.beginSimulatedRecordingForTesting(grace: 5)

        for _ in 0..<20 { recorder.updateLevels(dt: 1, rawMicLevel: 0.4, rawCallLevel: 0) }
        XCTAssertEqual(seen().shown, [.callAudioSilent])
        XCTAssertEqual(seen().urgent, [.callAudioSilent])
        XCTAssertEqual(recorder.warnings, [.callAudioSilent])

        recorder.updateLevels(dt: 1, rawMicLevel: 0.4, rawCallLevel: 0.4)
        XCTAssertEqual(seen().cleared, [.callAudioSilent])
        XCTAssertTrue(recorder.warnings.isEmpty)
    }

    func testAMicrophoneThatHearsNothingIsReported() {
        let recorder = SessionRecorder()
        let seen = watched(recorder)
        recorder.beginSimulatedRecordingForTesting(grace: 5)
        for _ in 0..<20 { recorder.updateLevels(dt: 1, rawMicLevel: 0, rawCallLevel: 0.4) }
        XCTAssertEqual(seen().urgent, [.microphoneSilent])
    }

    func testATherapistWhoMostlyListensIsNotWarned() {
        let recorder = SessionRecorder()
        let seen = watched(recorder)
        recorder.beginSimulatedRecordingForTesting(grace: 5)
        recorder.updateLevels(dt: 1, rawMicLevel: 0.4, rawCallLevel: 0.4)
        for _ in 0..<600 { recorder.updateLevels(dt: 1, rawMicLevel: 0, rawCallLevel: 0.4) }
        XCTAssertTrue(seen().shown.isEmpty)
    }

    func testAudioThatCannotBeWrittenIsReportedOnceForBothTracks() {
        struct DiskFull: Error {}
        let recorder = SessionRecorder()
        let seen = watched(recorder)
        recorder.beginSimulatedRecordingForTesting(grace: 5)

        recorder.micWriteFailed("full")
        recorder.callAudioWriteFailed(DiskFull())
        for _ in 0..<20 { recorder.updateLevels(dt: 1, rawMicLevel: 0, rawCallLevel: 0) }

        XCTAssertEqual(seen().urgent, [.recordingNotSaving], "silence that follows from it isn't a second problem")
        XCTAssertNil(recorder.callAudioProblem, "the pane must not say the microphone is still being recorded")
        XCTAssertEqual(recorder.recordingHealth.snapshot.writeFailures, 1)
        XCTAssertTrue(recorder.isRecording)
    }

    func testCallAudioThatNeverWorkedHereShowsABannerButNoNotification() {
        let recorder = SessionRecorder()
        let seen = watched(recorder)
        recorder.callAudioDidNotStart("off", expected: false)
        XCTAssertEqual(seen().shown, [.callAudioNotRecorded])
        XCTAssertTrue(seen().urgent.isEmpty)
        XCTAssertEqual(recorder.callAudioProblem, "off")
    }

    func testCallAudioThatWorkedBeforeAndDoesNotStartIsNotified() {
        let recorder = SessionRecorder()
        let seen = watched(recorder)
        recorder.beginSimulatedRecordingForTesting(grace: 5)
        recorder.callAudioDidNotStart("denied", expected: true)
        for _ in 0..<20 { recorder.updateLevels(dt: 1, rawMicLevel: 0.4, rawCallLevel: 0) }
        XCTAssertEqual(seen().urgent, [.callAudioNotRecorded], "its silence isn't a second notice")
    }

    func testCallAudioThatStopsPartWayIsReportedOnce() async {
        struct Gone: Error {}
        let recorder = SessionRecorder()
        let seen = watched(recorder)
        recorder.callAudioRestarts = CallAudioRestartPolicy(delays: [])
        recorder.beginSimulatedRecordingForTesting()
        for _ in 0..<2 {
            recorder.callAudioStopped(Gone())
            await recorder.callAudioTask?.value
        }
        XCTAssertEqual(seen().urgent, [.callAudioStopped])
        XCTAssertNotNil(recorder.callAudioProblem)
        XCTAssertTrue(recorder.isRecording)
    }

    // MARK: Call audio that is slow, or stops part-way

    /// Starts a recording whose call stream opens, and reopens, through `opening`.
    private func record(
        with recorder: SessionRecorder, into dest: URL, opening: @escaping () async throws -> Void
    ) async {
        recorder.callAudioGrants = CallAudioGrantStore(
            defaults: UserDefaults(suiteName: "SessionRecorderTests-\(UUID().uuidString)")!, build: "test")
        recorder.callStreamStartOverride = opening
        _ = await recorder.start(
            micURL: dest.appendingPathComponent("mic.caf"), callURL: dest.appendingPathComponent("call.caf"),
            context: context(UUID()))
    }

    func testRecordingIsUnderWayAndCanBeStoppedWhileCallAudioNeverAnswers() async {
        let (recorder, tempRoot, _, dest) = makeStagingRecorder()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let began = Date()
        // Waiting on another task's value ignores cancellation, as a hung system call does.
        let hung = Task.detached { try? await Task.sleep(nanoseconds: 60_000_000_000) }
        defer { hung.cancel() }
        await record(with: recorder, into: dest) { _ = await hung.value }

        XCTAssertTrue(recorder.isRecording)
        XCTAssertFalse(recorder.isStarting)
        XCTAssertTrue(recorder.warnings.isEmpty)
        await recorder.stop()

        XCTAssertEqual(recorder.state, .idle)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.appendingPathComponent("mic.caf").path))
        XCTAssertLessThan(Date().timeIntervalSince(began), 30)
    }

    func testCallAudioThatStopsIsOpenedAgainWithoutBotheringAnyone() async {
        struct Gone: Error {}
        let (recorder, tempRoot, _, dest) = makeStagingRecorder()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let seen = watched(recorder)
        recorder.callAudioRestarts = CallAudioRestartPolicy(delays: [0])
        var opened = 0
        await record(with: recorder, into: dest) { opened += 1 }
        await recorder.callAudioTask?.value
        XCTAssertEqual(opened, 1)

        recorder.callAudioStopped(Gone())
        await recorder.callAudioTask?.value

        XCTAssertEqual(opened, 2)
        XCTAssertTrue(recorder.isRecording)
        XCTAssertTrue(seen().shown.isEmpty)
        XCTAssertNil(recorder.callAudioProblem)
        await recorder.stop()
    }

    func testCallAudioThatCannotBeOpenedAgainIsGivenUpAndReported() async {
        struct Gone: Error {}
        let (recorder, tempRoot, _, dest) = makeStagingRecorder()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let seen = watched(recorder)
        recorder.callAudioRestarts = CallAudioRestartPolicy(delays: [0, 0])
        var opened = 0
        await record(with: recorder, into: dest) {
            opened += 1
            if opened > 1 { throw Gone() }
        }
        await recorder.callAudioTask?.value

        recorder.callAudioStopped(Gone())
        await recorder.callAudioTask?.value

        XCTAssertEqual(opened, 3, "the first stream and two more tries")
        XCTAssertEqual(seen().urgent, [.callAudioStopped])
        XCTAssertNotNil(recorder.callAudioProblem)
        XCTAssertTrue(recorder.isRecording, "the microphone carries on")
        await recorder.stop()
    }

    func testCallAudioTheUserStoppedIsNotOpenedAgain() async {
        let (recorder, tempRoot, _, dest) = makeStagingRecorder()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let seen = watched(recorder)
        recorder.callAudioRestarts = CallAudioRestartPolicy(delays: [0, 0])
        var opened = 0
        await record(with: recorder, into: dest) { opened += 1 }
        await recorder.callAudioTask?.value

        recorder.callAudioStopped(
            NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userStopped.rawValue))
        await recorder.callAudioTask?.value

        XCTAssertEqual(opened, 1)
        XCTAssertEqual(seen().urgent, [.callAudioStopped])
        await recorder.stop()
    }

    func testCallAudioThatIsAwayForLongerIsReportedAndTheReportWithdrawnWhenItReturns() async {
        struct Gone: Error {}
        let (recorder, tempRoot, _, dest) = makeStagingRecorder()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let seen = watched(recorder)
        recorder.callAudioRestarts = CallAudioRestartPolicy(delays: [0])
        recorder.callLossGrace = 0
        var opened = 0
        var canReturn = false
        await record(with: recorder, into: dest) {
            opened += 1
            while opened > 1, !canReturn { try await Task.sleep(nanoseconds: 5_000_000) }
        }
        await recorder.callAudioTask?.value

        recorder.callAudioStopped(Gone())
        let deadline = Date().addingTimeInterval(5)
        while recorder.warnings.isEmpty, Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(recorder.warnings, [.callAudioStopped])

        canReturn = true
        await recorder.callAudioTask?.value
        XCTAssertEqual(seen().cleared, [.callAudioStopped])
        XCTAssertTrue(recorder.warnings.isEmpty)
        XCTAssertNil(recorder.callAudioProblem)
        await recorder.stop()
    }

    func testASilentCallThatIsPickedUpAgainIsNotNotifiedTwice() async {
        struct Gone: Error {}
        let recorder = SessionRecorder()
        let seen = watched(recorder)
        recorder.callAudioRestarts = CallAudioRestartPolicy(delays: [0])
        recorder.callLossGrace = 0
        var canReturn = false
        recorder.callStreamStartOverride = {
            while !canReturn { try await Task.sleep(nanoseconds: 5_000_000) }
        }
        func listen() {
            for _ in 0..<10 { recorder.updateLevels(dt: 1, rawMicLevel: 0.4, rawCallLevel: 0) }
        }
        recorder.beginSimulatedRecordingForTesting(grace: 5)
        listen()
        recorder.callAudioStopped(Gone())
        let deadline = Date().addingTimeInterval(5)
        while !recorder.warnings.contains(.callAudioStopped), Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        listen()
        XCTAssertEqual(recorder.warnings, [.callAudioStopped], "one reason at a time")

        canReturn = true
        await recorder.callAudioTask?.value
        listen()

        XCTAssertEqual(recorder.warnings, [.callAudioSilent])
        XCTAssertEqual(seen().urgent, [.callAudioSilent, .callAudioStopped])
    }

    func testStoppingTheRecordingEndsTheTriesToGetCallAudioBack() async {
        struct Gone: Error {}
        let (recorder, tempRoot, _, dest) = makeStagingRecorder()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let seen = watched(recorder)
        recorder.callAudioRestarts = CallAudioRestartPolicy(delays: [30])
        var opened = 0
        await record(with: recorder, into: dest) { opened += 1 }
        await recorder.callAudioTask?.value
        recorder.callAudioStopped(Gone())

        await recorder.stop()
        await recorder.callAudioTask?.value

        XCTAssertEqual(opened, 1)
        XCTAssertTrue(seen().shown.isEmpty)
        XCTAssertEqual(recorder.state, .idle)
    }

    func testCallAudioThatDidNotStartIsNotAlsoReportedAsStopped() async {
        struct Gone: Error {}
        let recorder = SessionRecorder()
        let seen = watched(recorder)
        recorder.callAudioRestarts = CallAudioRestartPolicy(delays: [])
        recorder.beginSimulatedRecordingForTesting()
        recorder.callAudioDidNotStart("denied", expected: true)
        recorder.callAudioStopped(Gone())
        await recorder.callAudioTask?.value
        XCTAssertEqual(seen().shown, [.callAudioNotRecorded])
    }

    func testCallAudioThatStopsWhileTheRecordingIsStillStartingIsReported() async {
        struct Gone: Error {}
        let (recorder, tempRoot, _, dest) = makeStagingRecorder()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let seen = watched(recorder)
        recorder.callAudioRestarts = CallAudioRestartPolicy(delays: [])
        recorder.audioCaptureStartOverride = { _, _ in
            await MainActor.run { recorder.callAudioStopped(Gone()) }
        }
        _ = await recorder.start(
            micURL: dest.appendingPathComponent("mic.caf"), callURL: dest.appendingPathComponent("call.caf"),
            context: context(UUID()))
        recorder.audioCaptureStartOverride = nil
        await recorder.callAudioTask?.value
        XCTAssertEqual(seen().urgent, [.callAudioStopped])
        await recorder.stop()
    }

    // MARK: A therapist who sees clients in person

    /// One recording. `heardAfter` is when the call is first heard, if ever.
    private func recordOnce(_ recorder: SessionRecorder, seconds: Int, heardAfter: Int = .max) async {
        recorder.beginSimulatedRecordingForTesting(grace: 5)
        for second in 0..<seconds {
            recorder.updateLevels(dt: 1, rawMicLevel: 0.4, rawCallLevel: second >= heardAfter ? 0.4 : 0)
        }
        await recorder.stop()
    }

    func testAChimeLateInAnInPersonSessionDoesNotStartTheCountAgain() async {
        let recorder = SessionRecorder()
        await recordOnce(recorder, seconds: 10)
        await recordOnce(recorder, seconds: 10, heardAfter: 7)
        XCTAssertEqual(recorder.callAudioAbsence.count, 2)
        await recordOnce(recorder, seconds: 10, heardAfter: 2)
        XCTAssertEqual(recorder.callAudioAbsence.count, 0)
    }

    func testAClientWhoJoinsLateCountsAsCallAudio() async {
        let recorder = SessionRecorder()
        for _ in 0..<CallAudioAbsence.limit { recorder.callAudioAbsence.note(hadCallAudio: false) }
        await recordOnce(recorder, seconds: 60, heardAfter: 20)
        XCTAssertEqual(recorder.callAudioAbsence.count, 0, "a call was heard, so its absence isn't usual")
    }

    func testARecordingTooShortToTellIsNotCounted() async {
        let recorder = SessionRecorder()
        recorder.callAudioAbsence.note(hadCallAudio: false)
        await recordOnce(recorder, seconds: 3)
        XCTAssertEqual(recorder.callAudioAbsence.count, 1)
    }

    func testCallAudioThatNeverStartsStopsBeingNotifiedOnceItIsUsual() {
        let recorder = SessionRecorder()
        for _ in 0..<CallAudioAbsence.limit { recorder.callAudioAbsence.note(hadCallAudio: false) }
        let seen = watched(recorder)
        recorder.callAudioDidNotStart("off", expected: true)
        XCTAssertEqual(seen().shown, [.callAudioNotRecorded])
        XCTAssertTrue(seen().urgent.isEmpty)
    }

    func testTheCountOfRecordingsWithoutCallAudioLastsAcrossLaunches() throws {
        let suite = "CallAudioAbsence-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var absence = CallAudioAbsence(defaults: defaults)
        for _ in 0..<CallAudioAbsence.limit { absence.note(hadCallAudio: false) }
        XCTAssertTrue(CallAudioAbsence(defaults: defaults).isUsual)
        absence.note(hadCallAudio: true)
        XCTAssertFalse(CallAudioAbsence(defaults: defaults).isUsual)
    }

    func testCallAudioErrorsWithNothingRecordingRaiseNoNotice() {
        struct Gone: Error {}
        let recorder = SessionRecorder()
        let seen = watched(recorder)
        recorder.callAudioStopped(Gone())
        XCTAssertTrue(seen().shown.isEmpty)
    }

    func testANewRecordingStartsWithoutTheLastOnesWarnings() async {
        let (recorder, tempRoot, _, dest) = makeStagingRecorder()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let seen = watched(recorder)
        recorder.micWriteFailed("full")
        _ = await recorder.start(
            micURL: dest.appendingPathComponent("mic.caf"), callURL: dest.appendingPathComponent("call.caf"),
            context: context(UUID()))
        XCTAssertEqual(seen().cleared, [.recordingNotSaving])
        XCTAssertTrue(recorder.warnings.isEmpty)
        await recorder.stop()
    }

    func testLowDiskSpaceIsMentionedOnlyWhenItIsKnownToBeLow() {
        for (free, warns) in [(nil, false), (0, false), (1_000_000_000, true), (500_000_000_000, false)] as [(Int64?, Bool)] {
            let recorder = SessionRecorder()
            let seen = watched(recorder)
            recorder.freeSpace = { _ in free }
            recorder.warnIfLowOnSpace()
            let expected: [SecurityAlert] = warns ? [.lowDiskSpace] : []
            XCTAssertEqual(seen().shown, expected)
            XCTAssertTrue(seen().urgent.isEmpty)
        }
    }

    // MARK: Quitting and failed starts

    func testQuittingMidRecordingKeepsTheAudioAndDoesNotStartTranscription() async {
        let (recorder, tempRoot, stagingRoot, dest) = makeStagingRecorder()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        var stopped: [SessionRecorder.ActiveRecording] = []
        recorder.onStopped = { stopped.append($0) }
        let id = UUID()
        let destMic = dest.appendingPathComponent("mic.caf")
        _ = await recorder.start(micURL: destMic, callURL: dest.appendingPathComponent("call.caf"), context: context(id))

        await recorder.shutDown()

        XCTAssertEqual(try? Data(contentsOf: destMic), Data("live audio".utf8), "the take is put in the session on the way out")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingRoot.appendingPathComponent(id.uuidString).path))
        XCTAssertTrue(stopped.isEmpty, "no transcription starts while the app is quitting")
        XCTAssertFalse(recorder.hasOpenRecording)
    }

    func testQuittingWhenTheTakeCannotBeSealedLeavesItStagedForTheNextLaunch() async {
        let (recorder, tempRoot, stagingRoot, dest) = makeStagingRecorder()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        var notices: [SecurityAlert] = []
        recorder.onNotice = { notices.append($0) }
        let id = UUID()
        let key = ProtectionKey(SymmetricKey(size: .bits256))
        let destMic = dest.appendingPathComponent("mic.caf")
        _ = await recorder.start(
            micURL: destMic, callURL: dest.appendingPathComponent("call.caf"), context: context(id),
            protector: FileProtector(keyReference: key, requiresKey: true))
        key.revoke()

        await recorder.shutDown()

        let staged = stagingRoot.appendingPathComponent(id.uuidString).appendingPathComponent("mic.caf")
        XCTAssertEqual(try? Data(contentsOf: staged), Data("live audio".utf8), "never lost")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destMic.path), "and never left as plaintext in the session")
        XCTAssertEqual(notices, [.recordingEncryptionDeferred])
    }

    func testQuittingWithNothingRecordingDoesNothing() async {
        let (recorder, tempRoot, _, _) = makeStagingRecorder()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        var stopped = 0
        var notices = 0
        recorder.onStopped = { _ in stopped += 1 }
        recorder.onNotice = { _ in notices += 1 }
        await recorder.shutDown()
        XCTAssertEqual(stopped, 0)
        XCTAssertEqual(notices, 0)
        XCTAssertEqual(recorder.state, .idle)
    }

    func testAnOrdinaryStopReportsTheFinishedRecordingOnce() async {
        let (recorder, tempRoot, _, dest) = makeStagingRecorder()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        var stopped: [UUID] = []
        recorder.onStopped = { stopped.append($0.sessionID) }
        let id = UUID()
        _ = await recorder.start(
            micURL: dest.appendingPathComponent("mic.caf"), callURL: dest.appendingPathComponent("call.caf"), context: context(id))

        await recorder.stop()
        await recorder.stop()

        XCTAssertEqual(stopped, [id])
    }

    func testAStartThatFailsLeavesNothingStagedAndIsReported() async {
        let (recorder, tempRoot, stagingRoot, dest) = makeStagingRecorder()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        recorder.audioCaptureStartOverride = { mic, _ in
            try Data("partial".utf8).write(to: mic)
            throw CancellationError()
        }
        let id = UUID()

        let error = await recorder.start(
            micURL: dest.appendingPathComponent("mic.caf"), callURL: dest.appendingPathComponent("call.caf"), context: context(id))

        XCTAssertNotNil(error)
        guard case .error = recorder.state else { return XCTFail("The failure must be surfaced") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingRoot.appendingPathComponent(id.uuidString).path))
        XCTAssertNil(recorder.stagingSessionID)
        XCTAssertFalse(recorder.hasOpenRecording)
        XCTAssertNil(recorder.active)
    }
}

final class CallAudioWatchTests: XCTestCase {
    private func listen(_ watch: inout CallAudioWatch, level: Float, seconds: Int, step: TimeInterval = 1) {
        for _ in 0..<Int(Double(seconds) / step) { watch.observe(level: level, dt: step) }
    }

    func testNotSilentBeforeTheGracePeriodEnds() {
        var watch = CallAudioWatch(grace: 90)
        listen(&watch, level: 0, seconds: 89)
        XCTAssertFalse(watch.isSilent)
    }

    func testSilentOnceTheWholeGracePeriodWasQuiet() {
        var watch = CallAudioWatch(grace: 90)
        listen(&watch, level: 0, seconds: 90)
        XCTAssertTrue(watch.isSilent)
    }

    func testAnySoundBeforeTheDeadlineClearsItForGood() {
        var watch = CallAudioWatch(grace: 90)
        listen(&watch, level: 0, seconds: 60)
        watch.observe(level: 0.4, dt: 1)
        listen(&watch, level: 0, seconds: 600)
        XCTAssertTrue(watch.heardSound)
        XCTAssertFalse(watch.isSilent)
    }

    func testSoundAfterTheWarningClearsIt() {
        var watch = CallAudioWatch(grace: 90)
        listen(&watch, level: 0, seconds: 120)
        XCTAssertTrue(watch.isSilent)
        watch.observe(level: 0.3, dt: 0.07)
        XCTAssertFalse(watch.isSilent)
    }

    func testSoundIsACallOnceEnoughOfItWasHeardPausesLeftOut() {
        var watch = CallAudioWatch(grace: 5)
        listen(&watch, level: 0, seconds: 10)
        listen(&watch, level: 0.4, seconds: 20)
        XCTAssertFalse(watch.heardCall)
        listen(&watch, level: 0, seconds: 600)
        XCTAssertFalse(watch.heardCall, "silence adds nothing")
        listen(&watch, level: 0.4, seconds: 10)
        XCTAssertTrue(watch.heardCall)
        watch.reset()
        XCTAssertFalse(watch.heardCall)
    }

    func testAQuietPatientMidSessionNeverTripsIt() {
        var watch = CallAudioWatch(grace: 90)
        listen(&watch, level: 0.5, seconds: 5)
        listen(&watch, level: 0, seconds: 3_000)
        XCTAssertFalse(watch.isSilent)
    }

    func testNoiseFloorBelowTheThresholdCountsAsSilence() {
        var watch = CallAudioWatch(grace: 10)
        listen(&watch, level: CallAudioWatch.audibleLevel, seconds: 10)
        XCTAssertTrue(watch.isSilent)
    }

    func testPollSizedStepsAddUp() {
        var watch = CallAudioWatch(grace: 90)
        listen(&watch, level: 0, seconds: 90, step: 1.0 / 15.0)
        XCTAssertTrue(watch.isSilent)
    }

    func testBadInputIsIgnored() {
        var watch = CallAudioWatch(grace: 5)
        watch.observe(level: 0, dt: 0)
        watch.observe(level: 0, dt: -3)
        XCTAssertEqual(watch.listened, 0)
        watch.observe(level: .nan, dt: 5)
        XCTAssertFalse(watch.heardSound)
        XCTAssertTrue(watch.isSilent)
    }

    func testResetStartsOver() {
        var watch = CallAudioWatch(grace: 5)
        listen(&watch, level: 0, seconds: 5)
        watch.reset()
        XCTAssertFalse(watch.isSilent)
        XCTAssertEqual(watch.listened, 0)
        watch.observe(level: 0.5, dt: 1)
        watch.reset()
        XCTAssertFalse(watch.heardSound)
    }

    @MainActor
    func testIdleRecorderIsNotFlaggedSilent() {
        XCTAssertFalse(SessionRecorder().callAudioSilent)
    }

    @MainActor
    func testUpdateLevelsFeedsCallAudioWatchAndExcludesPausedTime() async {
        let recorder = SessionRecorder()
        recorder.beginSimulatedRecordingForTesting(grace: 10)
        XCTAssertTrue(recorder.isRecording)
        XCTAssertFalse(recorder.callAudioSilent)

        // 9 seconds of unpaused silence on the call track (< 10s grace).
        for _ in 0..<9 {
            recorder.updateLevels(dt: 1.0, rawMicLevel: 0.4, rawCallLevel: 0)
        }
        XCTAssertFalse(recorder.callAudioSilent)
        XCTAssertGreaterThan(recorder.levels.mic, 0)

        // Pause the recording: meters drop to zero and 30 seconds of polling
        // while paused must not advance CallAudioWatch.
        recorder.pause()
        XCTAssertTrue(recorder.isPaused)
        XCTAssertEqual(recorder.levels.mic, 0)
        XCTAssertEqual(recorder.levels.call, 0)
        for _ in 0..<30 {
            recorder.updateLevels(dt: 1.0, rawMicLevel: 0.4, rawCallLevel: 0)
        }
        XCTAssertFalse(recorder.callAudioSilent, "paused time must not count toward call-audio silence")

        // Resume and poll 1 more unpaused second of silence -> reaches 10s grace.
        recorder.resume()
        XCTAssertFalse(recorder.isPaused)
        recorder.updateLevels(dt: 1.0, rawMicLevel: 0.4, rawCallLevel: 0)
        XCTAssertTrue(recorder.callAudioSilent)

        // Audible call audio clears the warning and updates the call meter.
        recorder.updateLevels(dt: 1.0, rawMicLevel: 0.4, rawCallLevel: 0.5)
        XCTAssertFalse(recorder.callAudioSilent)
        XCTAssertGreaterThan(recorder.levels.call, 0)

        await recorder.stop()
        XCTAssertFalse(recorder.isRecording)
        XCTAssertFalse(recorder.callAudioSilent)
    }
}
