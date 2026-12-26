#if DEBUG
import XCTest
@testable import Aletheia

private struct NoSpotlight: SpotlightIndexing {
    func replaceIndex(with entries: [SpotlightEntry]) {}
    func clear() {}
}

private final class TitleLog: AppNotifying, @unchecked Sendable {
    private let lock = NSLock()
    private var kept: [AppNotificationContent] = []
    var posted: [AppNotificationContent] { lock.lock(); defer { lock.unlock() }; return kept }
    var titles: [String] { posted.map(\.title) }
    func requestAuthorization() async {}
    func post(_ content: AppNotificationContent) async { lock.lock(); kept.append(content); lock.unlock() }
}

/// The note "Write the summary after recording" asks for is owed until it is
/// written: one failure or a quit doesn't lose it, and when it can't be written
/// the therapist is told.
@MainActor
final class AutoNoteRetryTests: XCTestCase {
    private var root: URL!
    private var suite = ""
    private var settings: AppSettings!
    private var encryption: EncryptionManager!
    private var appModel: AppModel!
    private var engine: ScriptedModel!
    private var notifier: TitleLog!
    private var integrations: Integrations!
    private var clock = Date()
    private var locked = false
    private var patient: Patient!
    private var session: SessionRecord!

    private var scheduler: DigestScheduler { integrations.digestScheduler }

    override func setUp() async throws {
        try XCTSkipUnless(LlamaRuntime.isBuilt, "llama runtime not linked")
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "auto-note-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        settings = AppSettings(defaults: defaults)
        settings.dataRootURL = root
        settings.summarizesAfterRecording = true
        settings.summariesPaused = false
        let folder = root!
        encryption = EncryptionManager(
            dataRootProvider: { folder }, deviceKeys: ProcessMemoryDeviceKeyStore(), defaults: defaults)
        appModel = AppModel(
            settings: settings, encryption: encryption, spotlightIndexer: NoSpotlight(),
            featureRegistry: .compose(tier: .dev, from: FeatureRegistry.allModules))
        engine = ScriptedModel(fallback: ["Client reports a better week."])
        notifier = TitleLog()
        clock = Date()
        locked = false
        integrations = Integrations(
            settings: settings, engine: engine, notifier: notifier, now: { [unowned self] in self.clock })
        let store = try XCTUnwrap(appModel.store)
        patient = try store.createPatient(name: "Dana Cole")
        session = try store.createSession(for: patient)
        try store.saveTranscript("[00:01] You: How was the week?\n[00:05] Client: Busy.", for: patient, session: session)
        appModel.refreshPatients()
        scheduler.drafter = AutoNoteDrafter(appModel: appModel, integrations: integrations, settings: settings)
        scheduler.attach(
            context: { [unowned self] in
                guard let store = self.appModel.store else { return nil }
                return DigestScheduler.Context(
                    store: store, patients: self.appModel.patients, service: self.integrations.makeAssistantService())
            },
            activity: { [unowned self] in DigestActivity(locked: self.locked) })
    }

    override func tearDown() async throws {
        guard root != nil else { return }
        await scheduler.shutDown()
        await integrations.inferenceQueue.shutDown()
        settings.dataRootURL = nil
        SessionSearch.index = SearchIndex()   // AppModel pointed it at this test's folder
        integrations = nil
        appModel = nil
        encryption = nil
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    private var note: String? {
        appModel.store?.note(for: patient, session: session, format: settings.progressNoteFormat)
    }

    private func fails(once: Bool) {
        engine.add(.init(marker: nil, answer: .fails(LocalLLMEngineError.generationFailed("It broke off.")), once: once))
    }

    private func wait(_ what: String, seconds: TimeInterval = 20, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), "never: \(what)")
    }

    /// Lets everything already started settle, and the scheduler look again.
    private func lookAgain() async throws {
        for _ in 0..<20 {
            scheduler.evaluate()
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func testOneFailureIsTriedAgainAfterAPause() async throws {
        fails(once: true)

        scheduler.noteWanted(patient: patient, session: session)
        try await wait("the first try") { self.engine.finishedCount == 1 }
        try await lookAgain()

        XCTAssertNil(note)
        XCTAssertEqual(scheduler.notesWanted, 1, "still owed")
        XCTAssertEqual(engine.startedCount, 1, "not tried again at once")
        XCTAssertEqual(notifier.titles, [])

        clock = clock.addingTimeInterval(DigestSchedulePolicy.failureBackoff)
        try await wait("the note") { self.scheduler.evaluate(); return self.note != nil && self.scheduler.notesWanted == 0 }
        try await wait("the notification") { !self.notifier.posted.isEmpty }
        XCTAssertEqual(notifier.titles, ["Summary ready"])
    }

    func testAfterThreeFailuresItStopsAndSaysSo() async throws {
        fails(once: false)

        scheduler.noteWanted(patient: patient, session: session)
        for tries in 1...DigestSchedulePolicy.noteTries {
            XCTAssertEqual(scheduler.notesWanted, 1)
            try await wait("try \(tries)") { self.scheduler.evaluate(); return self.engine.finishedCount == tries }
            try await lookAgain()
            clock = clock.addingTimeInterval(DigestSchedulePolicy.failureBackoff)
        }

        XCTAssertEqual(scheduler.notesWanted, 0)
        try await wait("the notification") { !self.notifier.posted.isEmpty }
        try await lookAgain()
        XCTAssertEqual(engine.startedCount, DigestSchedulePolicy.noteTries)
        XCTAssertEqual(notifier.titles, ["Summary not written"])
        XCTAssertFalse(notifier.posted.contains { $0.body.contains("Dana") || $0.body.contains("Cole") })
    }

    /// A long session's note waits for its summary, but not for one that keeps failing.
    func testALongSessionWhoseSummaryKeepsFailingIsNotHeldBackForGood() async throws {
        let long = (0..<60).map { String(format: "[%02d:00] You: Minute %d of the session.", $0, $0) }.joined(separator: "\n")
        XCTAssertFalse(LongSessionNote.readsWhole(long), "long enough to need its summary first")
        try XCTUnwrap(appModel.store).saveTranscript(long, for: patient, session: session)
        fails(once: false)

        scheduler.transcriptSaved(patient: patient, session: session)
        scheduler.noteWanted(patient: patient, session: session)
        try await wait("the therapist to be told") {
            self.clock = self.clock.addingTimeInterval(60)
            self.scheduler.evaluate()
            return !self.notifier.posted.isEmpty
        }

        XCTAssertEqual(notifier.titles, ["Summary not written"])
        XCTAssertEqual(scheduler.notesWanted, 0)
    }

    func testANoteStillOwedIsListedAtQuitWithItsTries() async throws {
        fails(once: false)
        locked = true
        scheduler.noteWanted(patient: patient, session: session, tries: 1)
        let owed = { (tries: Int) in
            [InterruptedWork(kind: .note, patientID: self.patient.id, sessionFolder: self.session.folderName, tries: tries)]
        }
        XCTAssertEqual(scheduler.interruptedWork(), owed(1), "one not started yet")

        locked = false
        scheduler.evaluate()
        try await wait("the try") { self.engine.finishedCount == 1 }
        try await lookAgain()
        XCTAssertEqual(scheduler.interruptedWork(), owed(2), "one that failed")

        settings.summarizesAfterRecording = false
        try await lookAgain()
        XCTAssertEqual(scheduler.interruptedWork(), [], "nothing is owed once the setting is off")
    }

    /// A note that ends just as its folder locks is written again after the
    /// unlock, and that isn't a failed try.
    func testANoteThatEndsAsTheFolderLocksIsWrittenAgain() async throws {
        try await encryption.enable(passphrase: "test-passphrase-1", iterations: 100_000)
        engine.add(.init(marker: nil, answer: .writesThenHolds("Client reports"), once: true))
        scheduler.noteWanted(patient: patient, session: session)
        try await wait("the note to be under way") { self.engine.heldCount == 1 }

        encryption.lock()
        engine.release()
        try await wait("the run to end") { self.engine.finishedCount == 1 }
        try await lookAgain()
        XCTAssertEqual(scheduler.interruptedWork().map(\.tries), [0], "still owed, with no try counted")
        XCTAssertEqual(integrations.lockedNotes.count, 0, "nothing of it is kept")

        try encryption.unlock(passphrase: "test-passphrase-1")
        try await wait("the note") { self.scheduler.evaluate(); return self.note != nil }
        XCTAssertEqual(note?.contains("better week"), true)
    }

    /// An encrypted folder that is locked says nothing about whether the note is
    /// still wanted, so it stays owed.
    func testALockedFolderKeepsTheNoteOwed() async throws {
        try await encryption.enable(passphrase: "test-passphrase-1", iterations: 100_000)
        encryption.lock()

        scheduler.noteWanted(patient: patient, session: session)
        try await lookAgain()
        XCTAssertEqual(scheduler.notesWanted, 1)
        XCTAssertEqual(engine.startedCount, 0)

        try encryption.unlock(passphrase: "test-passphrase-1")
        try await wait("the note") { self.scheduler.evaluate(); return self.note != nil }
    }
}
#endif
