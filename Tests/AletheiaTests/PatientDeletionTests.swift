import XCTest
@testable import Aletheia

/// Deleting a patient removes everything or nothing: what stops a delete stops
/// it with every record still there, and one that was cut short is settled the
/// next time the folder is opened. Synthetic records only.
final class PatientDeletionTests: XCTestCase {
    private var base: URL!
    private var root: URL!
    private var staging: URL!
    private var comments: CommentStore!
    private var store: Store!
    private var patient: Patient!
    private var session: SessionRecord!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        base = fm.temporaryDirectory.appendingPathComponent("PatientDeletion-\(UUID().uuidString)", isDirectory: true)
        root = base.appendingPathComponent("data", isDirectory: true)
        staging = base.appendingPathComponent("Staging", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        comments = try XCTUnwrap(CommentStore(root: root))
        store = Store(root: root, commentStore: comments)
        patient = try store.createPatient(name: "Jane Doe")
        session = try store.createSession(for: patient)
        try store.saveTranscript("[00:01] You: Hello.", for: patient, session: session)
        XCTAssertTrue(comments.saveNote(sessionID: session.id, text: "private note"))
        XCTAssertTrue(comments.saveChatThread(ChatThread(title: "Thread"), patientID: patient.id))
    }

    override func tearDownWithError() throws {
        store = nil
        comments = nil
        try? fm.removeItem(at: base)
    }

    private var transcriptURL: URL {
        store.sessionDir(for: patient, session: session).appendingPathComponent("transcript.txt")
    }

    /// Where the patient's folder is while a delete is under way.
    private var hiddenFolder: URL {
        root.appendingPathComponent("Patients", isDirectory: true)
            .appendingPathComponent(".deleting-\(patient.id.uuidString)", isDirectory: true)
    }

    private func assertRefused(
        _ expected: PatientDeletionError, by store: Store? = nil, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let target: Store = store ?? self.store!
        XCTAssertThrowsError(try target.deletePatient(patient, stagingRoot: staging), file: file, line: line) {
            XCTAssertEqual($0 as? PatientDeletionError, expected, file: file, line: line)
        }
        try assertEverythingIsThere(file: file, line: line)
    }

    private func assertEverythingIsThere(file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try store.listPatients().map(\.id), [patient.id], file: file, line: line)
        XCTAssertTrue(fm.fileExists(atPath: transcriptURL.path), file: file, line: line)
        XCTAssertFalse(fm.fileExists(atPath: hiddenFolder.path), file: file, line: line)
        XCTAssertEqual(comments.note(sessionID: session.id), "private note", file: file, line: line)
        XCTAssertEqual(comments.chatThreads(patientID: patient.id).count, 1, file: file, line: line)
    }

    // MARK: Refused, with nothing changed

    func testAFileLockedInFinderRefusesTheDelete() throws {
        try fm.setAttributes([.immutable: true], ofItemAtPath: transcriptURL.path)
        defer { try? fm.setAttributes([.immutable: false], ofItemAtPath: transcriptURL.path) }
        try assertRefused(.filesLocked)
    }

    func testASessionFolderThatCannotBeChangedRefusesTheDelete() throws {
        let folder = store.sessionDir(for: patient, session: session)
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        try assertRefused(.filesLocked)
    }

    func testADatabaseThatIsNotOpenRefusesTheDelete() throws {
        try assertRefused(.databaseUnavailable, by: Store(root: root, commentStore: nil, openDatabaseIfMissing: false))
    }

    func testALockedFolderRefusesTheDelete() throws {
        let locked = Store(root: root, protector: .locked, commentStore: comments)
        XCTAssertThrowsError(try locked.deletePatient(patient, stagingRoot: staging)) {
            XCTAssertEqual($0 as? FileProtector.ProtectorError, .locked)
        }
        try assertEverythingIsThere()
    }

    func testAPatientsFolderThatCannotBeRenamedRefusesTheDelete() throws {
        let patients = root.appendingPathComponent("Patients", isDirectory: true)
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: patients.path)
        XCTAssertThrowsError(try store.deletePatient(patient, stagingRoot: staging)) {
            XCTAssertEqual($0 as? PatientDeletionError, .filesLocked)
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: patients.path)
        try assertEverythingIsThere()
    }

    // MARK: Damage doesn't stop it

    private func assertGone(file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertTrue(try store.listPatients().isEmpty, file: file, line: line)
        let left = try fm.contentsOfDirectory(atPath: root.appendingPathComponent("Patients").path)
        XCTAssertEqual(left, [], file: file, line: line)
        XCTAssertEqual(comments.note(sessionID: session.id), "", file: file, line: line)
        XCTAssertTrue(comments.chatThreads(patientID: patient.id).isEmpty, file: file, line: line)
        XCTAssertEqual(comments.isPurged(patientID: patient.id), false, file: file, line: line)
    }

    func testADamagedSessionIsDeletedWithTheRestAndTheUserIsTold() throws {
        let damaged = try store.createSession(for: patient, on: Date(timeIntervalSince1970: 0))
        XCTAssertTrue(comments.saveNote(sessionID: damaged.id, text: "unmatched"))
        try Data("not json".utf8).write(
            to: store.sessionDir(for: patient, session: damaged).appendingPathComponent("session.json"))

        let outcome = try store.deletePatient(patient, stagingRoot: staging)

        XCTAssertEqual(outcome, PatientDeletionOutcome(sessionsUnmatched: true))
        XCTAssertEqual(outcome.notice, "The patient was deleted. " + PatientDeletionOutcome.sessionsUnmatchedText)
        try assertGone()
        XCTAssertEqual(comments.note(sessionID: damaged.id), "unmatched", "what the notice says may remain")
    }

    func testTheAppShowsTheNoticeAboutADamagedSession() throws {
        try Data("not json".utf8).write(
            to: store.sessionDir(for: patient, session: session).appendingPathComponent("session.json"))
        let appModel = try makeAppModel()
        try appModel.deletePatient(patient)
        XCTAssertTrue(appModel.patients.isEmpty)
        XCTAssertEqual(appModel.errorMessage?.contains(PatientDeletionOutcome.sessionsUnmatchedText), true)
    }

    func testAPatientRecordDamagedSinceItWasListedDoesNotStopTheDelete() throws {
        try Data("not json".utf8).write(to: store.patientDir(for: patient).appendingPathComponent("patient.json"))
        XCTAssertNil(try store.deletePatient(patient, stagingRoot: staging).notice)
        try assertGone()
    }

    func testWithoutASafetySnapshotTheDeleteGoesAheadAndSaysSo() throws {
        // A file where the backups folder goes, so the snapshot can't be written.
        let backups = BackupLayout.root(dataRoot: root)
        try? fm.removeItem(at: backups)
        try Data().write(to: backups)
        XCTAssertEqual(
            try store.deletePatient(patient, stagingRoot: staging), PatientDeletionOutcome(snapshotMissing: true))
        try assertGone()
    }

    // MARK: Failed part-way, and put back

    func testAPurgeTheDatabaseRejectsPutsThePatientBackWithEveryRow() throws {
        // Fails the last write of the purge, after the rows have been deleted in the same transaction.
        let other = try SQLitePersistenceCore(opening: CommentStore.databaseURL(root: root))
        try other.executeRaw("""
            CREATE TRIGGER refuse BEFORE INSERT ON records WHEN NEW.kind = 'patientPurge'
            BEGIN SELECT RAISE(ABORT, 'refused'); END;
            """)
        try assertRefused(.databaseRefused)
    }

    // MARK: Cut short, and settled at the next launch

    func testADeleteCutShortBeforeThePurgeBringsThePatientBack() throws {
        try fm.moveItem(at: store.patientDir(for: patient), to: hiddenFolder)
        XCTAssertTrue(try store.listPatients().isEmpty)

        let next = Store(root: root, commentStore: comments)
        next.finishInterruptedDeletions(stagingRoot: staging)

        try assertEverythingIsThere()
    }

    func testADeleteCutShortAfterThePurgeIsFinished() throws {
        XCTAssertTrue(comments.purgePatientRecords(patientID: patient.id, sessionIDs: [session.id]))
        try fm.moveItem(at: store.patientDir(for: patient), to: hiddenFolder)
        let staged = try stageTake(for: session.id)

        let next = Store(root: root, commentStore: comments)
        next.finishInterruptedDeletions(stagingRoot: staging)

        XCTAssertFalse(fm.fileExists(atPath: hiddenFolder.path))
        XCTAssertFalse(fm.fileExists(atPath: staged.path))
        XCTAssertTrue(try next.listPatients().isEmpty)
        XCTAssertEqual(comments.isPurged(patientID: patient.id), false, "nothing about the patient is kept once it is done")
    }

    func testALeftoverThatCannotAllBeRemovedKeepsItsRecordUntilItCan() throws {
        XCTAssertTrue(comments.purgePatientRecords(patientID: patient.id, sessionIDs: [session.id]))
        try fm.moveItem(at: store.patientDir(for: patient), to: hiddenFolder)
        let locked = hiddenFolder.appendingPathComponent(session.folderName, isDirectory: true)
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }

        store.finishInterruptedDeletions(stagingRoot: staging)
        XCTAssertTrue(fm.fileExists(atPath: hiddenFolder.appendingPathComponent("patient.json").path))
        XCTAssertEqual(comments.isPurged(patientID: patient.id), true)
        XCTAssertTrue(try store.listPatients().isEmpty)

        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
        store.finishInterruptedDeletions(stagingRoot: staging)
        try assertGone()
    }

    /// The patient's folder came back from a backup while a hidden one was still there.
    private func leaveAnEarlierCopyHidden() throws {
        try fm.copyItem(at: store.patientDir(for: patient), to: hiddenFolder)
    }

    func testDeletingARestoredPatientAlsoRemovesFilesLeftByAnEarlierDelete() throws {
        try leaveAnEarlierCopyHidden()
        XCTAssertTrue(comments.purgePatientRecords(patientID: patient.id, sessionIDs: [session.id]))
        XCTAssertNil(try store.deletePatient(patient, stagingRoot: staging).notice)
        try assertGone()
    }

    func testFinishingAnEarlierDeleteLeavesARestoredPatientAlone() throws {
        try leaveAnEarlierCopyHidden()
        XCTAssertTrue(comments.purgePatientRecords(patientID: patient.id, sessionIDs: []))
        let staged = try stageTake(for: session.id)

        store.finishInterruptedDeletions(stagingRoot: staging)

        XCTAssertFalse(fm.fileExists(atPath: hiddenFolder.path))
        XCTAssertTrue(fm.fileExists(atPath: transcriptURL.path))
        XCTAssertTrue(fm.fileExists(atPath: staged.path), "a recording under way isn't the deleted patient's")
        XCTAssertEqual(try store.listPatients().map(\.id), [patient.id])
    }

    func testDeletingARestoredPatientAlsoRemovesTheCopyFromADeleteThatDidNotGoThrough() throws {
        try leaveAnEarlierCopyHidden()
        store.finishInterruptedDeletions(stagingRoot: staging)
        XCTAssertTrue(fm.fileExists(atPath: hiddenFolder.path), "neither copy replaces the other")
        XCTAssertEqual(try store.listPatients().map(\.id), [patient.id])

        XCTAssertNil(try store.deletePatient(patient, stagingRoot: staging).notice)
        try assertGone()
    }

    func testWithoutTheDatabaseALeftoverIsLeftAlone() throws {
        try fm.moveItem(at: store.patientDir(for: patient), to: hiddenFolder)
        let next = Store(root: root, commentStore: nil, openDatabaseIfMissing: false)
        next.finishInterruptedDeletions(stagingRoot: staging)
        XCTAssertTrue(fm.fileExists(atPath: hiddenFolder.path), "it can't tell whether the delete went through")
        XCTAssertTrue(try next.listPatients().isEmpty)
    }

    func testOpeningTheFolderInTheAppFinishesADelete() throws {
        XCTAssertTrue(comments.purgePatientRecords(patientID: patient.id, sessionIDs: [session.id]))
        try fm.moveItem(at: store.patientDir(for: patient), to: hiddenFolder)
        let appModel = try makeAppModel()
        XCTAssertFalse(fm.fileExists(atPath: hiddenFolder.path))
        XCTAssertTrue(appModel.patients.isEmpty)
    }

    // MARK: What goes with the patient

    private func stageTake(for id: UUID, setAside: Bool = false) throws -> URL {
        let folder = setAside
            ? OrphanAudioSweep.quarantineDirectory(stagingRoot: staging).appendingPathComponent("\(id.uuidString)-\(UUID().uuidString)")
            : Store.stagingDir(for: id, in: staging)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("take".utf8).write(to: folder.appendingPathComponent("mic.caf"))
        return folder
    }

    func testStagedAndSetAsideAudioOfThePatientGoesAndNobodyElses() throws {
        let mine = [try stageTake(for: session.id), try stageTake(for: session.id, setAside: true)]
        let others = [try stageTake(for: UUID()), try stageTake(for: UUID(), setAside: true)]

        XCTAssertEqual(try store.deletePatient(patient, stagingRoot: staging), PatientDeletionOutcome())

        for folder in mine { XCTAssertFalse(fm.fileExists(atPath: folder.path)) }
        for folder in others { XCTAssertTrue(fm.fileExists(atPath: folder.path)) }
        XCTAssertFalse(fm.fileExists(atPath: hiddenFolder.path))
        XCTAssertEqual(comments.isPurged(patientID: patient.id), false)
    }

    func testAnAnswerFinishedAfterTheDeleteIsNotSaved() throws {
        let other = try store.createPatient(name: "John Roe")
        let answer = [ChatMessage(role: .assistant, text: "An answer")]
        try store.deletePatient(patient, stagingRoot: staging)

        XCTAssertThrowsError(try store.saveChatThread(ChatThread(title: "Late", messages: answer), for: patient))
        XCTAssertThrowsError(try store.saveSessionChat(answer, for: patient, session: session))
        // Also through the store built when the folder was unlocked again meanwhile.
        XCTAssertThrowsError(try Store(root: root, commentStore: comments).saveSessionChat(answer, for: patient, session: session))

        XCTAssertTrue(comments.chatThreads(patientID: patient.id).isEmpty)
        XCTAssertTrue(comments.sessionChat(sessionID: session.id).isEmpty)
        XCTAssertNoThrow(try store.saveChatThread(ChatThread(title: "Theirs", messages: answer), for: other))
    }

    func testAFolderThatIsOnlyMissingDoesNotCountAsDeleted() throws {
        try fm.moveItem(at: store.patientDir(for: patient), to: base.appendingPathComponent("elsewhere"))
        XCTAssertNoThrow(try store.saveChatThread(ChatThread(title: "Kept"), for: patient))
        XCTAssertEqual(comments.chatThreads(patientID: patient.id).count, 2)
    }

    // MARK: Recording

    @MainActor
    func testStoppingARecordingWhoseSessionFolderIsGoneKeepsTheTakeStaged() async throws {
        let recorder = SessionRecorder(stagingDirectoryURL: staging)
        recorder.audioCaptureStartOverride = { mic, _ in try Data("live audio".utf8).write(to: mic) }
        var notices = 0
        recorder.onNotice = { _ in notices += 1 }
        let started = await recorder.start(
            micURL: store.micRecordingURL(for: patient, session: session),
            callURL: store.callRecordingURL(for: patient, session: session),
            context: recordingContext())
        XCTAssertNil(started)
        let folder = store.patientDir(for: patient)
        try fm.removeItem(at: folder)

        await recorder.stop()

        XCTAssertFalse(fm.fileExists(atPath: folder.path), "no folder comes back for a recording nothing would list")
        let staged = Store.stagingDir(for: session.id, in: staging).appendingPathComponent("mic.caf")
        XCTAssertEqual(try Data(contentsOf: staged), Data("live audio".utf8))
        XCTAssertEqual(notices, 1)
        guard case .error = recorder.state else { return XCTFail("the user must be told") }
    }

    @MainActor
    func testAPatientBeingRecordedIsNotDeleted() async throws {
        let appModel = try makeAppModel()
        let recorder = SessionRecorder(stagingDirectoryURL: staging)
        recorder.audioCaptureStartOverride = { _, _ in }
        appModel.patientDeletionRefusal = { [weak recorder] patient, sessions in
            PatientDeletionPolicy.refusal(for: patient, sessions: sessions, recorder: recorder, transcription: nil)
        }
        let started = await recorder.start(
            micURL: store.micRecordingURL(for: patient, session: session),
            callURL: store.callRecordingURL(for: patient, session: session),
            context: recordingContext())
        XCTAssertNil(started)

        XCTAssertThrowsError(try appModel.deletePatient(patient)) {
            XCTAssertEqual($0 as? PatientDeletionError, .inUse(PatientDeletionPolicy.recording))
        }
        try assertEverythingIsThere()

        await recorder.stop()
        try appModel.deletePatient(patient)
        XCTAssertTrue(appModel.patients.isEmpty)
    }

    func testALateChatSaveForADeletedPatientRaisesNoNotice() throws {
        let appModel = try makeAppModel()
        let store = try XCTUnwrap(appModel.store)
        try appModel.deletePatient(patient)
        let saved = appModel.attemptSave("chat") { try store.saveChatThread(ChatThread(title: "Late"), for: self.patient) }
        XCTAssertFalse(saved)
        XCTAssertNil(appModel.saveFailureSubject)
    }

    // MARK: Helpers

    @MainActor
    private func recordingContext() -> SessionRecorder.ActiveRecording {
        .init(sessionID: session.id, patientID: patient.id, patientName: patient.name,
              patientSlug: patient.slug, sessionFolder: session.folderName)
    }

    private struct NoSpotlight: SpotlightIndexing {
        func replaceIndex(with entries: [SpotlightEntry]) {}
        func clear() {}
    }

    /// An app model over the test's data folder.
    private func makeAppModel() throws -> AppModel {
        let suite = "PatientDeletionTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            SessionSearch.index = SearchIndex()   // AppModel pointed it at this test's folder
            defaults.removePersistentDomain(forName: suite)
        }
        let dataRoot = root!
        let settings = AppSettings(defaults: defaults)
        settings.dataRootURL = dataRoot
        let encryption = EncryptionManager(dataRootProvider: { dataRoot }, defaults: defaults)
        return AppModel(settings: settings, encryption: encryption, spotlightIndexer: NoSpotlight())
    }
}
