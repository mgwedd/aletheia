import Combine
import CryptoKit
import XCTest
@testable import Aletheia

private final class MemoryDeviceKeys: DeviceKeyStoring {
    var storage: [String: SymmetricKey] = [:]
    func save(_ key: SymmetricKey, for id: String) throws { storage[id] = key }
    func load(for id: String) -> SymmetricKey? { storage[id] }
    func delete(for id: String) { storage[id] = nil }
}

private struct NoopSpotlight: SpotlightIndexing {
    func replaceIndex(with entries: [SpotlightEntry]) {}
    func clear() {}
}

/// "Back up now": writes an encrypted archive to a user-chosen local folder,
/// refuses synced folders, and records the backup exactly once on success and
/// never otherwise. Everything runs in a temp folder with in-memory key storage.
final class BackupNowTests: XCTestCase {
    private var base: URL!
    private var dataRoot: URL!
    private var destination: URL!
    private var originalRoot: URL?
    private var originalFlag = false
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var originalScratch: URL!
    private var encryption: EncryptionManager!
    private var appModel: AppModel!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("BackupNowTests-\(UUID().uuidString)", isDirectory: true)
        dataRoot = base.appendingPathComponent("data", isDirectory: true)
        destination = base.appendingPathComponent("out", isDirectory: true)
        for dir in [dataRoot!, destination!] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        originalScratch = PrivateStaging.root
        PrivateStaging.root = base.appendingPathComponent("Scratch", isDirectory: true)
        suiteName = "BackupNowTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let settings = AppSettings.shared
        originalRoot = settings.dataRootURL
        originalFlag = settings.localEncryptedBackupEnabled
        settings.dataRootURL = dataRoot
        settings.localEncryptedBackupEnabled = false
        let root = dataRoot!
        encryption = EncryptionManager(dataRootProvider: { root }, deviceKeys: MemoryDeviceKeys(), defaults: defaults)
        appModel = AppModel(settings: settings, encryption: encryption, spotlightIndexer: NoopSpotlight())
    }

    override func tearDownWithError() throws {
        appModel = nil
        encryption = nil
        AppSettings.shared.dataRootURL = originalRoot
        AppSettings.shared.localEncryptedBackupEnabled = originalFlag
        PrivateStaging.root = originalScratch
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: base)
    }

    private func enableEncryption() async throws {
        _ = try await encryption.enable(passphrase: "test-passphrase-1", iterations: 100_000)
        XCTAssertTrue(encryption.isUnlocked)
    }

    private func backupRuns() -> Int {
        (appModel.audit?.entries() ?? []).filter { $0.action == .backupRun }.count
    }

    private func archives(in folder: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == EncryptedBackupArchive.fileExtension }
    }

    func testSuccessWritesAnEncryptedArchiveAndRecordsOneBackupRun() async throws {
        try await enableEncryption()
        let outcome = await appModel.backUpNow(to: destination)
        guard case let .success(archive) = outcome else { return XCTFail("expected success, got \(outcome)") }
        XCTAssertEqual(archive.deletingLastPathComponent().standardizedFileURL.path, destination.standardizedFileURL.path)
        XCTAssertTrue(EncryptedBackupArchive.isArchive(archive))
        XCTAssertEqual(backupRuns(), 1)
        XCTAssertTrue(AppSettings.shared.localEncryptedBackupEnabled)
        XCTAssertTrue(Keystore.exists(at: destination), "the wrapped key is kept beside the archive")
    }

    /// The app's windows and menus observe these settings; changing one off the
    /// main thread makes AppKit abort.
    func testSuccessUpdatesSettingsOnTheMainThread() async throws {
        try await enableEncryption()
        var threads: [Bool] = []
        let watch = AppSettings.shared.$localEncryptedBackupEnabled.dropFirst().sink { _ in threads.append(Thread.isMainThread) }
        defer { watch.cancel() }
        _ = await appModel.backUpNow(to: destination)
        XCTAssertEqual(threads, [true])
    }

    func testRepeatedSuccessfulBackupsRecordOneRunEach() async throws {
        try await enableEncryption()
        _ = await appModel.backUpNow(to: destination)
        _ = await appModel.backUpNow(to: destination)
        XCTAssertEqual(backupRuns(), 2)
    }

    func testICloudFolderIsRefusedAndNothingIsWrittenOrRecorded() async throws {
        try await enableEncryption()
        appModel.backupFolderVerdict = { _ in .iCloudDrive }
        let outcome = await appModel.backUpNow(to: destination)
        guard case .failed = outcome else { return XCTFail("expected a refusal, got \(outcome)") }
        XCTAssertTrue(archives(in: destination).isEmpty)
        XCTAssertEqual(backupRuns(), 0)
        XCTAssertFalse(AppSettings.shared.localEncryptedBackupEnabled)
    }

    func testOtherSyncedAndNetworkFoldersAreRefused() async throws {
        try await enableEncryption()
        for verdict in [DataFolderPolicy.Verdict.thirdPartyCloud("Dropbox"), .networkVolume, .removableUnencrypted, .iCloudDesktopDocuments] {
            appModel.backupFolderVerdict = { _ in verdict }
            let outcome = await appModel.backUpNow(to: destination)
            guard case .failed = outcome else { return XCTFail("\(verdict) should be refused") }
        }
        XCTAssertEqual(backupRuns(), 0)
    }

    func testFolderInsideTheDataFolderIsRefused() async throws {
        try await enableEncryption()
        let inside = dataRoot.appendingPathComponent("backups", isDirectory: true)
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        let outcome = await appModel.backUpNow(to: inside)
        guard case .failed = outcome else { return XCTFail("expected a refusal, got \(outcome)") }
        XCTAssertEqual(backupRuns(), 0)
    }

    func testLockedOrUnencryptedFolderFailsWithoutRecording() async throws {
        let notEnabled = await appModel.backUpNow(to: destination)
        guard case .failed = notEnabled else { return XCTFail("expected failure without encryption") }
        try await enableEncryption()
        encryption.lock()
        let locked = await appModel.backUpNow(to: destination)
        guard case .failed = locked else { return XCTFail("expected failure while locked") }
        XCTAssertTrue(archives(in: destination).isEmpty)
        XCTAssertEqual(backupRuns(), 0)
    }

    func testFailedWriteDoesNotRecordABackup() async throws {
        try await enableEncryption()
        // A file where the destination folder should be makes the write fail.
        let blocker = base.appendingPathComponent("not-a-folder")
        try Data("x".utf8).write(to: blocker)
        let outcome = await appModel.backUpNow(to: blocker)
        guard case .failed = outcome else { return XCTFail("expected failure, got \(outcome)") }
        XCTAssertEqual(backupRuns(), 0)
        XCTAssertFalse(AppSettings.shared.localEncryptedBackupEnabled)
    }

    /// Every backup carries the key file it needs, so the passphrase and recovery
    /// key in use today open it, whatever the folder's first backup was made with.
    func testABackupOpensWithThePassphraseAndRecoveryKeyInUseWhenItWasMade() async throws {
        try await enableEncryption()
        _ = await appModel.backUpNow(to: destination)
        try encryption.changePassphrase(current: "test-passphrase-1", new: "test-passphrase-2", iterations: 100_000)
        let words = try encryption.replaceRecoveryKey(iterations: 100_000)

        let outcome = await appModel.backUpNow(to: destination)
        guard case let .success(archive) = outcome else { return XCTFail("expected success, got \(outcome)") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: LocalEncryptedBackupService.keyFile(for: archive).path))

        for (name, secret) in [("by-passphrase", "test-passphrase-2"), ("by-words", words)] {
            let target = base.appendingPathComponent(name, isDirectory: true)
            try BackupRestore.restore(archive: archive, passphrase: secret, into: target, fallbackKeystoreRoot: nil)
            XCTAssertTrue(Keystore.exists(at: target), name)
        }
        XCTAssertThrowsError(try BackupRestore.restore(
            archive: archive, passphrase: "not-the-passphrase", into: base.appendingPathComponent("never"),
            fallbackKeystoreRoot: nil
        )) { XCTAssertEqual($0 as? BackupRestore.Failure, .wrongPassphrase) }
    }

    func testABackupWhoseKeyFileCannotBeSavedFails() async throws {
        try await enableEncryption()
        try Data("{ not json".utf8).write(to: dataRoot.appendingPathComponent(Keystore.fileName))
        let outcome = await appModel.backUpNow(to: destination)
        guard case .failed = outcome else { return XCTFail("expected failure, got \(outcome)") }
        XCTAssertTrue(archives(in: destination).isEmpty)
        XCTAssertEqual(backupRuns(), 0)
    }

    func testOldArchivesArePrunedWithTheirKeyFiles() async throws {
        let (keystore, key) = try Keystore.create(passphrase: "test-passphrase-1", iterations: 100_000)
        for day in 1...3 {
            let old = destination.appendingPathComponent("2020010\(day)-000000-manual.\(EncryptedBackupArchive.fileExtension)")
            try Data("old".utf8).write(to: old)
            try keystore.write(file: LocalEncryptedBackupService.keyFile(for: old))
        }
        let database = base.appendingPathComponent("snap.sqlite")
        try Data("db".utf8).write(to: database)
        var service = LocalEncryptedBackupService(root: dataRoot, key: key, keep: 2)
        service.destinationOverride = destination
        service.keystore = keystore
        let outcome = await service.backUpFolder(root: dataRoot, databaseURL: database, reason: "manual")
        guard case let .success(newest) = outcome else { return XCTFail("expected success, got \(outcome)") }

        let kept = Set(archives(in: destination).map(\.lastPathComponent))
        XCTAssertEqual(kept, [newest.lastPathComponent, "20200103-000000-manual.\(EncryptedBackupArchive.fileExtension)"])
        let keyFiles = try FileManager.default.contentsOfDirectory(atPath: destination.path).filter { $0.hasSuffix(".keystore.json") }
        XCTAssertEqual(Set(keyFiles), Set(kept.map { $0 + ".keystore.json" }))
    }
}
