import XCTest
@testable import Aletheia

/// Hands back a fixed result and remembers which recordings it was given.
private final class TrackSpy: Transcribing, @unchecked Sendable {
    private let lock = NSLock()
    private let result: SessionTranscription
    private var seen: [[String]] = []

    init(_ result: SessionTranscription) { self.result = result }

    var isReady: Bool { true }
    /// The recordings that existed at each call.
    var runs: [[String]] { lock.lock(); defer { lock.unlock() }; return seen }

    func transcribeSession(
        micURL: URL?, callURL: URL?, onProgress: @escaping (TranscriptionProgress) -> Void
    ) async throws -> SessionTranscription {
        let present = [micURL, callURL].compactMap { $0 }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .map(\.lastPathComponent)
        record(present)
        return result
    }

    private func record(_ present: [String]) { lock.lock(); seen.append(present); lock.unlock() }
}

private final class TitleNotifier: AppNotifying, @unchecked Sendable {
    private let lock = NSLock()
    private var posted: [String] = []
    var titles: [String] { lock.lock(); defer { lock.unlock() }; return posted }
    func requestAuthorization() async {}
    func post(_ content: AppNotificationContent) async { add(content.title) }
    private func add(_ title: String) { lock.lock(); posted.append(title); lock.unlock() }
}

private struct NoSpotlight: SpotlightIndexing {
    func replaceIndex(with entries: [SpotlightEntry]) {}
    func clear() {}
}

private let bothSides = SessionTranscription(text: "[00:01] You: Hello.\n[00:03] Call audio: Hi.")

/// What a transcription does with a recording that is only partly in the
/// session, and with one where only the microphone held speech.
@MainActor
final class PartialRecordingTranscriptionTests: XCTestCase {
    private struct Desk {
        let coordinator: TranscriptionCoordinator
        let transcriber: TrackSpy
        let notifier: TitleNotifier
        let store: Store
        let patient: Patient
        let session: SessionRecord
        let stagingRoot: URL

        var mic: URL { store.micRecordingURL(for: patient, session: session) }
        var call: URL { store.callRecordingURL(for: patient, session: session) }
        var stagedMic: URL { store.stagingMicURL(for: session, in: stagingRoot) }
        var stagedCall: URL { store.stagingCallURL(for: session, in: stagingRoot) }
    }

    private func makeDesk(_ result: SessionTranscription = bothSides) throws -> Desk {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("transcription-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("data", isDirectory: true)
        let stagingRoot = base.appendingPathComponent("staging", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        let suite = "transcription-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: base)
        }
        let settings = AppSettings(defaults: defaults)
        settings.dataRootURL = root
        let encryption = EncryptionManager(
            dataRootProvider: { root }, deviceKeys: ProcessMemoryDeviceKeyStore(), defaults: defaults)
        let model = AppModel(settings: settings, encryption: encryption, spotlightIndexer: NoSpotlight())
        let store = try XCTUnwrap(model.store)
        let patient = try store.createPatient(name: "Test Patient")
        let session = try store.createSession(for: patient)
        let transcriber = TrackSpy(result)
        let notifier = TitleNotifier()
        let coordinator = TranscriptionCoordinator(
            appModel: model,
            integrations: Integrations(settings: settings, transcriber: transcriber, notifier: notifier),
            settings: settings, stagingRoot: stagingRoot)
        return Desk(
            coordinator: coordinator, transcriber: transcriber, notifier: notifier, store: store,
            patient: patient, session: session, stagingRoot: stagingRoot)
    }

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    private func transcribe(_ desk: Desk) async throws -> TranscriptionOutcome {
        let id = desk.session.id
        desk.coordinator.start(patient: desk.patient, session: desk.session)
        for _ in 0..<500 where desk.coordinator.outcomes[id] == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return try XCTUnwrap(desk.coordinator.takeOutcome(for: id), "the transcription did not end")
    }

    // MARK: Part of the recording still staged

    func testStagedCallAudioIsSavedIntoTheSessionAndTranscribed() async throws {
        let desk = try makeDesk()
        try write("mic", to: desk.mic)
        try write("call", to: desk.stagedCall)

        let outcome = try await transcribe(desk)

        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(desk.transcriber.runs, [["mic.caf", "call.caf"]])
        XCTAssertFalse(exists(desk.stagedCall))
        XCTAssertFalse(exists(desk.mic))
        XCTAssertFalse(exists(desk.call))
    }

    func testAudioPutInPlaceIsNotLeftToAnEarlierFailedDiscard() throws {
        let desk = try makeDesk()
        try write("call", to: desk.stagedCall)
        OrphanAudioSweep.markDiscardPending(for: desk.session.id, stagingRoot: desk.stagingRoot)

        XCTAssertTrue(OrphanAudioSweep.placeStagedAudio(
            for: desk.patient, session: desk.session, store: desk.store, protector: .passthrough,
            stagingRoot: desk.stagingRoot))

        XCTAssertTrue(exists(desk.call))
        XCTAssertFalse(OrphanAudioSweep.isDiscardPending(for: desk.session.id, stagingRoot: desk.stagingRoot))
    }

    func testNothingIsTranscribedOrDeletedWhileATrackCannotBeSaved() async throws {
        let desk = try makeDesk()
        try write("mic", to: desk.mic)
        try write("call", to: desk.stagedCall)
        let folder = desk.store.sessionDir(for: desk.patient, session: desk.session)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }

        let outcome = try await transcribe(desk)

        XCTAssertEqual(outcome, .failed(message: TranscriptionCoordinator.partNotSavedMessage))
        XCTAssertEqual(desk.transcriber.runs, [])
        XCTAssertEqual(try Data(contentsOf: desk.stagedCall), Data("call".utf8))
        XCTAssertEqual(try Data(contentsOf: desk.mic), Data("mic".utf8))
        XCTAssertEqual(desk.notifier.titles, ["Transcription needs attention"])
    }

    func testAStagedTakeNeverReplacesTheRecordingTheSessionHas() async throws {
        let desk = try makeDesk()
        try write("first take", to: desk.mic)
        try write("second take", to: desk.stagedMic)
        try write("second take, call", to: desk.stagedCall)

        let outcome = try await transcribe(desk)

        XCTAssertEqual(outcome, .failed(message: TranscriptionCoordinator.partNotSavedMessage))
        XCTAssertEqual(try Data(contentsOf: desk.mic), Data("first take".utf8))
        XCTAssertEqual(try Data(contentsOf: desk.stagedMic), Data("second take".utf8))
        XCTAssertFalse(exists(desk.call), "the two takes are not mixed")
    }

    func testTheRecordingInProgressIsLeftAlone() async throws {
        let desk = try makeDesk()
        let id = desk.session.id
        desk.coordinator.recordingSessionID = { id }
        try write("still recording", to: desk.stagedMic)

        let outcome = try await transcribe(desk)

        guard case .failed = outcome else { return XCTFail("got \(outcome)") }
        XCTAssertEqual(try Data(contentsOf: desk.stagedMic), Data("still recording".utf8))
        XCTAssertFalse(exists(desk.mic))
    }

    // MARK: Only the microphone held speech

    func testAMicrophoneOnlyTranscriptSaysSoAndFollowsTheUsualDeletionRule() async throws {
        let expected: [(TrackResult, String)] = [
            (.missing, "Only your microphone was recorded"),
            (.silent, "Only your microphone was recorded"),
            (.noSpeech, "No speech was found in the call audio"),
        ]
        for (call, reason) in expected {
            let desk = try makeDesk(SessionTranscription(text: "[00:01] You: Hello.", mic: .speech, call: call))
            try write("mic", to: desk.mic)
            if call != .missing { try write("call", to: desk.call) }

            let outcome = try await transcribe(desk)

            guard case .completedOneSided(let notice) = outcome else { return XCTFail("got \(outcome)") }
            XCTAssertTrue(notice.contains(reason), notice)
            XCTAssertTrue(notice.contains("every line is labeled You"), notice)
            XCTAssertFalse(exists(desk.mic), "\(call)")
            XCTAssertFalse(exists(desk.call), "\(call)")
            XCTAssertEqual(desk.notifier.titles, ["Only your microphone was transcribed"])
        }
    }

    func testOnlyAMicrophoneThatSpokeAloneHasANotice() {
        XCTAssertNil(SessionTranscription(text: "words", mic: .speech, call: .speech).oneSidedNotice)
        XCTAssertNil(SessionTranscription(text: "words", mic: .silent, call: .speech).oneSidedNotice)
        XCTAssertNil(SessionTranscription(text: "", mic: .noSpeech, call: .noSpeech).oneSidedNotice)
    }

    func testAFullTranscriptIsStillAPlainSuccess() async throws {
        let desk = try makeDesk()
        try write("mic", to: desk.mic)
        try write("call", to: desk.call)

        let outcome = try await transcribe(desk)

        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(desk.notifier.titles, ["Transcript ready"])
    }

    // MARK: What a track held

    func testATracksResultFromItsSegments() {
        func line(_ text: String) -> TranscribedLine {
            TranscribedLine(source: "Call audio", startTime: 0, endTime: 2, text: text)
        }
        XCTAssertEqual(WhisperTranscriber.result(of: nil), .silent)
        XCTAssertEqual(WhisperTranscriber.result(of: []), .noSpeech)
        XCTAssertEqual(WhisperTranscriber.result(of: [line("[BLANK_AUDIO]"), line("(music)")]), .noSpeech)
        XCTAssertEqual(WhisperTranscriber.result(of: [line("[BLANK_AUDIO]"), line("Hello there.")]), .speech)
    }
}
