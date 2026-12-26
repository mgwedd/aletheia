import CryptoKit
import XCTest
@testable import Aletheia

/// The saved data folder when it can't be reached, and when it may be changed.
@MainActor
final class DataFolderAvailabilityTests: XCTestCase {
    private struct NoopSpotlight: SpotlightIndexing {
        func replaceIndex(with entries: [SpotlightEntry]) {}
        func clear() {}
    }

    /// Counts the times the names in Spotlight were taken out.
    private final class CountingSpotlight: SpotlightIndexing {
        private(set) var emptied = 0
        func replaceIndex(with entries: [SpotlightEntry]) { if entries.isEmpty { emptied += 1 } }
        func clear() { emptied += 1 }
    }

    private final class MemoryDeviceKeys: DeviceKeyStoring {
        private var keys: [String: SymmetricKey] = [:]
        func save(_ key: SymmetricKey, for id: String) throws { keys[id] = key }
        func load(for id: String) -> SymmetricKey? { keys[id] }
        func delete(for id: String) { keys[id] = nil }
    }

    private let bookmarkKey = "dataRootBookmark"
    private let saved = Data("a folder on a disk that isn't here".utf8)
    private var defaults: UserDefaults!
    private var root: URL!

    override func setUpWithError() throws {
        let suite = "DataFolderAvailabilityTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let folder = root!
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func connected() -> SecurityScopedBookmark.Operations {
        let folder = root!
        return .init(
            resolveData: { _ in (url: folder, isStale: false) }, startAccessing: { _ in true },
            makeBookmark: { _ in Data() })
    }

    private func makeModel(_ settings: AppSettings, spotlight: SpotlightIndexing = NoopSpotlight()) -> AppModel {
        AppModel(
            settings: settings,
            encryption: EncryptionManager(
                dataRootProvider: { settings.dataRootURL }, deviceKeys: MemoryDeviceKeys(), defaults: defaults),
            spotlightIndexer: spotlight)
    }

    // MARK: - A folder that can't be reached

    func testAFolderThatCannotBeReachedIsNotAFirstLaunch() {
        defaults.set(saved, forKey: bookmarkKey)
        let settings = AppSettings(defaults: defaults)

        XCTAssertNil(settings.dataRootURL)
        XCTAssertTrue(settings.dataFolderUnavailable)
        XCTAssertFalse(FirstRunGate(settings: settings).sheetShows, "setup would read as a new install")
        XCTAssertEqual(defaults.data(forKey: bookmarkKey), saved, "the choice is kept")
        XCTAssertTrue(ToolHealth.dataFolderCheck(settings: settings).detail.contains(DataFolderUnavailable.title))
    }

    func testNoFolderEverChosenIsStillAFirstLaunch() {
        let settings = AppSettings(defaults: defaults)
        XCTAssertFalse(settings.dataFolderUnavailable)
        XCTAssertTrue(FirstRunGate(settings: settings).sheetShows)
        XCTAssertFalse(settings.reconnectDataFolder(operations: connected()), "there is nothing to try again")
    }

    func testTryingAgainOpensTheSavedFolderOnceItIsBack() {
        defaults.set(saved, forKey: bookmarkKey)
        let settings = AppSettings(defaults: defaults)

        XCTAssertFalse(settings.reconnectDataFolder(), "still not connected")
        XCTAssertTrue(settings.dataFolderUnavailable)
        XCTAssertEqual(defaults.data(forKey: bookmarkKey), saved)

        XCTAssertTrue(settings.reconnectDataFolder(operations: connected()))
        XCTAssertEqual(settings.dataRootURL, root)
        XCTAssertFalse(settings.dataFolderUnavailable)
        XCTAssertEqual(defaults.data(forKey: bookmarkKey), saved)
    }

    /// The activity log in it is checked then, as it would have been at launch.
    func testOpeningTheSavedFolderLaterStillChecksItsActivityLog() async throws {
        let key = SymmetricKey(size: .bits256)
        let log = AuditLog(root: root, keyProvider: { key })
        try log.record(.appUnlocked)
        try log.record(.appLocked)
        try log.core?.executeRaw("DROP TRIGGER IF EXISTS audit_no_update;")
        try log.core?.executeRaw("UPDATE audit_events SET detail = 'changed' WHERE seq = 2;")
        defaults.set(saved, forKey: bookmarkKey)
        let model = makeModel(AppSettings(defaults: defaults))
        XCTAssertNil(model.audit, "no folder was open at launch")

        XCTAssertTrue(model.reconnectDataFolder(operations: connected()))
        let deadline = Date().addingTimeInterval(10)
        while model.securityAlerts.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
        guard case .auditLogBroken? = model.securityAlerts.first else { return XCTFail("the log was not checked") }
    }

    /// An encrypted folder whose disk went away: nobody in it stays listed once it
    /// locks, and nothing says that the keystore was lost.
    func testAFolderThatLocksWhileItsDiskIsAwayShowsNobody() throws {
        defer { SessionSearch.setEncryptionLocked(false) }
        let disk = root.appendingPathComponent("disk", isDirectory: true)
        let folder = disk.appendingPathComponent("Data", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let settings = AppSettings(defaults: defaults)
        settings.dataRootURL = folder
        let spotlight = CountingSpotlight()
        let model = makeModel(settings, spotlight: spotlight)
        _ = try model.encryption.enableAndWait(passphrase: "correct horse battery", iterations: 100_000)
        _ = try XCTUnwrap(model.store).createPatient(name: "Test Patient")
        model.refreshPatients()
        XCTAssertEqual(model.patients.count, 1)

        try FileManager.default.moveItem(at: folder, to: root.appendingPathComponent("away", isDirectory: true))
        // As on a Mac: an app can't make a folder where a disk was.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: disk.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: disk.path) }
        let emptiedBefore = spotlight.emptied
        model.encryption.lock()

        XCTAssertTrue(model.patients.isEmpty)
        XCTAssertGreaterThan(spotlight.emptied, emptiedBefore, "nor in Spotlight")
        XCTAssertEqual(model.encryption.state, .keystoreMissing)
        XCTAssertEqual(DataFolderUnavailable.keystoreCover(folderIsThere: false).title, DataFolderUnavailable.title)
        XCTAssertEqual(DataFolderUnavailable.keystoreCover(folderIsThere: true).title, "The encryption keystore is missing")
    }

    // MARK: - Changing it while a session depends on it

    func testTheFolderCannotChangeWhileASessionIsBeingRecordedOrTranscribed() async throws {
        XCTAssertNil(DataFolderChange.refusal(recording: false, transcribing: false))
        XCTAssertEqual(DataFolderChange.refusal(recording: true, transcribing: false), DataFolderChange.busy)
        XCTAssertEqual(DataFolderChange.refusal(recording: false, transcribing: true), DataFolderChange.busy)

        let settings = AppSettings(defaults: defaults)
        settings.dataRootURL = root
        let model = makeModel(settings)
        let other = root.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        settings.dataFolderChangeRefusal = { DataFolderChange.busy }

        XCTAssertThrowsError(try settings.setDataRoot(other)) {
            XCTAssertEqual($0.localizedDescription, DataFolderChange.busy)
        }
        XCTAssertThrowsError(try settings.useStandardDataRoot()) {
            XCTAssertEqual($0.localizedDescription, DataFolderChange.busy)
        }
        XCTAssertFalse(model.chooseDataFolder(), "refused before a folder is asked for")
        XCTAssertEqual(model.errorMessage, DataFolderChange.busy)
        let restore = await model.restoreBackup(
            archive: root.appendingPathComponent("none"), passphrase: "unused", into: other)
        XCTAssertEqual(restore, .failed(DataFolderChange.busy))
        XCTAssertEqual(settings.dataRootURL, root)
    }

    func testTheAppRefusesWhileTheRecorderOrTheTranscriberIsAtWork() throws {
        let app = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/App/AletheiaApp.swift"), encoding: .utf8)
        let wiring = try XCTUnwrap(app.range(of: "settings.dataFolderChangeRefusal = {"))
        let body = app[wiring.upperBound...].prefix(400)
        for needle in ["$0.isBusy || $0.hasOpenRecording", "transcription?.isBusy"] {
            XCTAssertTrue(body.contains(needle), "missing \(needle)")
        }
    }

    /// A page on screen is keyed by this path, so it is rebuilt for another
    /// folder and left alone when the same one is only opened again.
    func testThePathAPageBelongsToFollowsTheFolderTheStoresAreOver() throws {
        let settings = AppSettings(defaults: defaults)
        settings.dataRootURL = root
        let model = makeModel(settings)
        let before = try XCTUnwrap(model.lastDataRootPath)
        model.rebuildStore()
        XCTAssertEqual(model.lastDataRootPath, before)

        let other = root.appendingPathComponent("copy", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        settings.dataRootURL = other
        XCTAssertEqual(model.lastDataRootPath, before, "the stores still read the first folder")
        model.rebuildStore()
        XCTAssertNotEqual(model.lastDataRootPath, before)
    }
}
