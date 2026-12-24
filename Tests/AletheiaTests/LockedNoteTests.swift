#if DEBUG
import XCTest
@testable import Aletheia

private struct NoSpotlight: SpotlightIndexing {
    func replaceIndex(with entries: [SpotlightEntry]) {}
    func clear() {}
}

private struct NoNotifier: AppNotifying {
    func requestAuthorization() async {}
    func post(_ content: AppNotificationContent) async {}
}

/// A note still being written when its encrypted folder locks is saved once the
/// folder is unlocked, without the lock keeping the folder's key for it.
@MainActor
final class LockedNoteTests: XCTestCase {
    private static let passphrase = "test-passphrase-1"
    private static let sentence = "Busy week, slept well."
    private static let written = "## Subjective\n" + sentence

    private var root: URL!
    private var other: URL!
    private var suite = ""
    private var settings: AppSettings!
    private var encryption: EncryptionManager!
    private var appModel: AppModel!
    private var engine: ScriptedModel!
    private var integrations: Integrations!
    private var patient: Patient!
    private var session: SessionRecord!
    private var alerts = 0

    override func setUp() async throws {
        try XCTSkipUnless(LlamaRuntime.isBuilt, "llama runtime not linked")
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = base.appendingPathComponent("Data", isDirectory: true)
        other = base.appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "locked-note-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let settings = AppSettings(defaults: defaults)
        settings.dataRootURL = root
        settings.progressNoteFormat = .soap
        self.settings = settings
        encryption = EncryptionManager(
            dataRootProvider: { settings.dataRootURL }, deviceKeys: ProcessMemoryDeviceKeyStore(), defaults: defaults)
        appModel = AppModel(
            settings: settings, encryption: encryption, spotlightIndexer: NoSpotlight(),
            featureRegistry: .compose(tier: .dev, from: FeatureRegistry.allModules))
        engine = ScriptedModel()
        integrations = Integrations(settings: settings, engine: engine, notifier: NoNotifier())
        try await encryption.enable(passphrase: Self.passphrase, iterations: 100_000)
        let store = try store()
        patient = try store.createPatient(name: "Dana Cole")
        session = try store.createSession(for: patient)
        try store.saveTranscript("[00:01] You: How was the week?\n[00:05] Client: Busy.", for: patient, session: session)
        appModel.refreshPatients()
        alerts = 0
    }

    override func tearDown() async throws {
        guard root != nil else { return }
        engine.releaseEverything()
        await integrations.inferenceQueue.shutDown()
        settings.dataRootURL = nil
        SessionSearch.setEncryptionLocked(false)
        SessionSearch.index = SearchIndex()   // AppModel pointed it at this test's folder
        integrations = nil
        appModel = nil
        encryption = nil
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    }

    private func store() throws -> Store { try XCTUnwrap(appModel.store) }

    private func note() throws -> String? { try store().note(for: patient, session: session, format: .soap) }

    private func wait(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(20)
        while !condition(), Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), "never: \(what)")
    }

    /// Long enough for the keeper to have looked, so "not saved" is a real observation.
    private func settle() async throws { try await Task.sleep(nanoseconds: 300_000_000) }

    /// Starts the note and returns while it is still being written.
    private func startWriting() async throws -> SessionNoteModel {
        engine.add(.init(marker: nil, answer: .writesThenHolds(Self.written), once: true))
        let inputs = SessionInputs()
        inputs.transcriptText = try XCTUnwrap(try store().readTranscript(for: patient, session: session))
        let pane = SessionNoteModel()
        pane.configure(
            appModel: appModel, integrations: integrations, settings: settings,
            patient: patient, session: session, material: inputs)
        pane.alert = { [weak self] _ in self?.alerts += 1 }
        pane.showSaved(for: .soap)
        pane.generate()
        try await wait("the note to be under way") { self.engine.heldCount == 1 }
        return pane
    }

    private func finishWriting(_ pane: SessionNoteModel) async throws {
        engine.release()
        try await wait("the run to end") { !pane.runner.isQueued && !pane.runner.isStreaming }
    }

    func testANoteFinishedWhileLockedIsSavedAtTheUnlock() async throws {
        let pane = try await startWriting()

        encryption.lock()
        XCTAssertNil(encryption.protector.heldKey, "the key isn't kept for the note")
        try await finishWriting(pane)
        XCTAssertEqual(integrations.lockedNotes.count, 1)
        XCTAssertNil(integrations.noteReady.notice, "not ready until it is saved")
        XCTAssertEqual(alerts, 0)

        try encryption.unlock(passphrase: Self.passphrase)
        try await wait("the note to be saved") { self.integrations.lockedNotes.count == 0 }

        XCTAssertEqual(try note()?.contains(Self.sentence), true)
        let store = try store()
        XCTAssertEqual(store.noteEditState(for: patient, session: session, format: .soap), .generated)
        XCTAssertEqual(
            store.noteTranscriptFingerprint(for: patient, session: session, format: .soap),
            NoteFreshness.fingerprint(of: "[00:01] You: How was the week?\n[00:05] Client: Busy."))
        XCTAssertEqual(integrations.noteReady.notice?.sessionID, session.id)
        XCTAssertNil(appModel.errorMessage)
    }

    func testANoteStillBeingWrittenAfterTheUnlockIsSaved() async throws {
        let pane = try await startWriting()

        encryption.lock()
        try encryption.unlock(passphrase: Self.passphrase)
        try await finishWriting(pane)

        try await wait("the note to be saved") { self.integrations.noteReady.notice != nil }
        XCTAssertEqual(try note()?.contains(Self.sentence), true)
        XCTAssertEqual(integrations.lockedNotes.count, 0)
    }

    func testANoteEditedMeanwhileIsLeftAlone() async throws {
        try store().saveGeneratedNote("An earlier note.", for: patient, session: session, format: .soap)
        let pane = try await startWriting()

        encryption.lock()
        try encryption.unlock(passphrase: Self.passphrase)
        try store().saveEditedNote("My own words.", for: patient, session: session, format: .soap)
        try await finishWriting(pane)

        try await wait("the note to be let go") { self.integrations.lockedNotes.count == 0 && self.appModel.errorMessage != nil }
        XCTAssertEqual(try note(), "My own words.")
        XCTAssertNil(try store().previousNote(for: patient, session: session, format: .soap))
        XCTAssertEqual(appModel.errorMessage, LockedNoteKeeper.noteChangedMessage)
        XCTAssertNil(integrations.noteReady.notice)
    }

    func testANoteSignedMeanwhileIsLeftAlone() async throws {
        try store().saveGeneratedNote("An earlier note.", for: patient, session: session, format: .soap)
        let pane = try await startWriting()

        encryption.lock()
        try encryption.unlock(passphrase: Self.passphrase)
        try store().signNote(for: patient, session: session, format: .soap)
        try await finishWriting(pane)

        try await wait("the note to be let go") { self.appModel.errorMessage != nil }
        XCTAssertEqual(try note(), "An earlier note.")
        guard case .signed = try store().noteLifecycle(for: patient, session: session, format: .soap) else {
            return XCTFail("the signature no longer matches the note")
        }
    }

    /// Even a copy of the folder, with the same session in it, isn't the folder it
    /// was written for. The text isn't kept behind the other folder's records either.
    func testOpeningAnotherFolderDropsTheNoteAndSaysSo() async throws {
        try FileManager.default.copyItem(at: root, to: other)
        let pane = try await startWriting()
        encryption.lock()
        try await finishWriting(pane)

        settings.dataRootURL = other
        appModel.rebuildStore()
        try await wait("the note to be dropped") { self.integrations.lockedNotes.count == 0 }
        XCTAssertEqual(appModel.errorMessage, LockedNoteKeeper.folderChangedMessage)

        try encryption.unlock(passphrase: Self.passphrase)
        try await settle()
        XCTAssertEqual(appModel.patients.map(\.id), [patient.id], "the copy is open")
        XCTAssertNil(try note(), "nothing is saved in the copy")

        settings.dataRootURL = root
        appModel.rebuildStore()
        try encryption.unlock(passphrase: Self.passphrase)
        try await settle()
        XCTAssertNil(try note())
        XCTAssertNil(integrations.noteReady.notice)
    }

    func testANoteForADeletedSessionIsDropped() async throws {
        let pane = try await startWriting()
        encryption.lock()
        try await finishWriting(pane)

        let folder = try store().sessionDir(for: patient, session: session)
        try FileManager.default.removeItem(at: folder)
        try encryption.unlock(passphrase: Self.passphrase)
        try await wait("the note to be dropped") { self.integrations.lockedNotes.count == 0 }

        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "nothing is written for it")
        XCTAssertNil(integrations.noteReady.notice)
    }
}
#endif
