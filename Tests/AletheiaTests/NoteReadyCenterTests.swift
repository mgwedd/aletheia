import XCTest
@testable import Aletheia

/// NOTE-22: a finished note is announced in the main window and opens on its Notes tab.
@MainActor
final class NoteReadyCenterTests: XCTestCase {
    private var tempRoot: URL!
    private var store: Store!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        store = Store(root: tempRoot)
    }

    override func tearDownWithError() throws {
        AppNavigator.shared.pendingPatientID = nil
        AppNavigator.shared.pendingSession = nil
        try? FileManager.default.removeItem(at: tempRoot)
    }

    func testAnnouncesTheFormatWithoutTheNameInItsTitle() throws {
        let patient = try store.createPatient(name: "Jane Doe")
        let session = try store.createSession(for: patient)
        let center = NoteReadyCenter()

        center.announce(patient: patient, session: session, format: .soap)

        XCTAssertEqual(center.notice?.title, "SOAP note ready")
        XCTAssertFalse(center.notice?.title.contains("Jane") ?? true)
        XCTAssertEqual(center.notice?.detail.hasPrefix("Jane Doe · "), true)
    }

    func testANoteThatFailedSaysSoWithoutTheNameInItsTitle() throws {
        let patient = try store.createPatient(name: "Jane Doe")
        let center = NoteReadyCenter()

        center.announce(patient: patient, session: try store.createSession(for: patient), format: .soap, ready: false)

        XCTAssertEqual(center.notice?.title, "SOAP note didn't finish")
        XCTAssertEqual(center.notice?.isReady, false)
    }

    func testOpenGoesToTheNoteAndClearsTheNotice() throws {
        let patient = try store.createPatient(name: "Jane Doe")
        let session = try store.createSession(for: patient)
        let center = NoteReadyCenter()
        center.announce(patient: patient, session: session, format: .dap)

        center.open()

        XCTAssertNil(center.notice)
        XCTAssertEqual(AppNavigator.shared.pendingPatientID, patient.id)
        XCTAssertEqual(AppNavigator.shared.pendingSession, AppNavigator.PendingSession(
            patientID: patient.id, sessionID: session.id, initialTab: .notes, initialNoteFormat: .dap))
    }

    func testDismissClearsTheNotice() throws {
        let patient = try store.createPatient(name: "Jane Doe")
        let center = NoteReadyCenter()
        center.announce(patient: patient, session: try store.createSession(for: patient), format: .soap)

        center.dismiss()

        XCTAssertNil(center.notice)
    }

    // MARK: A patient who is gone

    private struct NoSpotlight: SpotlightIndexing {
        func replaceIndex(with entries: [SpotlightEntry]) {}
        func clear() {}
    }

    /// The app on `tempRoot`, with a notice up for each check to look at.
    private func openApp(_ check: @MainActor (AppModel, AppSettings, EncryptionManager, NoteReadyCenter, Patient) async throws -> Void) async throws {
        let suite = "note-ready-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            SessionSearch.setEncryptionLocked(false)
            SessionSearch.index = SearchIndex()   // AppModel pointed it at this test's folder
        }
        let settings = AppSettings(defaults: defaults)
        settings.dataRootURL = tempRoot
        let encryption = EncryptionManager(
            dataRootProvider: { settings.dataRootURL }, deviceKeys: ProcessMemoryDeviceKeyStore(), defaults: defaults)
        let appModel = AppModel(settings: settings, encryption: encryption, spotlightIndexer: NoSpotlight())
        let folder = try XCTUnwrap(appModel.store)
        let patient = try folder.createPatient(name: "Jane Doe")
        let session = try folder.createSession(for: patient)
        appModel.refreshPatients()
        let center = NoteReadyCenter()
        center.watchPatients(of: appModel)
        center.announce(patient: patient, session: session, format: .soap)
        try await check(appModel, settings, encryption, center, patient)
        settings.dataRootURL = nil
    }

    /// Lets what the patients list set off on the main queue run.
    private func settle() async throws { try await Task.sleep(nanoseconds: 100_000_000) }

    func testTheNoticeGoesWithItsPatient() async throws {
        try await openApp { appModel, _, _, center, patient in
            let other = try XCTUnwrap(appModel.store).createPatient(name: "Sam Lee")
            appModel.refreshPatients()
            try await self.settle()
            try appModel.deletePatient(other)
            try await self.settle()
            XCTAssertNotNil(center.notice, "another patient's delete leaves it")

            try appModel.deletePatient(patient)
            try await self.settle()
            XCTAssertNil(center.notice)
        }
    }

    func testTheNoticeStaysThroughALockAndGoesWithItsFolder() async throws {
        let other = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: other) }
        try await openApp { appModel, settings, encryption, center, _ in
            _ = try await encryption.enable(passphrase: "test-passphrase-1", iterations: 100_000)
            encryption.lock()
            try await self.settle()
            XCTAssertNotNil(center.notice, "a locked folder lists nobody")
            try encryption.unlock(passphrase: "test-passphrase-1")
            try await self.settle()
            XCTAssertNotNil(center.notice)

            settings.dataRootURL = other
            appModel.rebuildStore()
            try await self.settle()
            XCTAssertNil(center.notice)
        }
    }
}
