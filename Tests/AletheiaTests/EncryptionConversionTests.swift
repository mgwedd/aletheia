@testable import Aletheia
import Combine
import CryptoKit
import XCTest

private struct NoSpotlight: SpotlightIndexing {
    func replaceIndex(with entries: [SpotlightEntry]) {}
    func clear() {}
}

/// A write to the folder that has begun and doesn't end until `release()`. A
/// conversion waits for it, so it also holds a conversion where it starts.
private final class WriteUnderWay: @unchecked Sendable {
    private let mayEnd = DispatchSemaphore(value: 0)

    init(through protector: FileProtector, ending: @escaping @Sendable () throws -> Void = {}) {
        let started = DispatchSemaphore(value: 0)
        let mayEnd = self.mayEnd
        DispatchQueue.global().async {
            try? protector.writing {
                started.signal()
                mayEnd.wait()
                try ending()
            }
        }
        started.wait()
    }

    func release() { mayEnd.signal() }
}

/// Stops its monitor once it has reported often enough, as a quit there would.
private final class StopAfter: @unchecked Sendable {
    private var left: Int
    private weak var monitor: ConversionMonitor?

    private init(_ reports: Int) { left = reports }

    static func monitor(reports: Int) -> ConversionMonitor {
        let stop = StopAfter(reports)
        let monitor = ConversionMonitor(.encrypting) { _ in stop.reported() }
        stop.monitor = monitor
        if reports == 0 { monitor.stop() }
        return monitor
    }

    private func reported() {
        left -= 1
        if left == 0 { monitor?.stop() }
    }
}

/// Turning encryption on or off rewrites the whole folder off the main thread. For
/// as long as that takes nothing else may write to it: a file sealed behind it would
/// be lost with the key, and a readable one would be left in an encrypted folder.
@MainActor
final class EncryptionConversionTests: XCTestCase {
    private static let passphrase = "test-passphrase-1"

    private var root: URL!
    private var suite = ""
    private var defaults: UserDefaults!
    private var settings: AppSettings!
    private var manager: EncryptionManager!
    private var appModel: AppModel!
    private var patient: Patient!
    private var session: SessionRecord!
    private let audio = Data((0..<200_000).map { UInt8($0 % 251) })

    override func setUp() async throws {
        suite = "encryption-conversion-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        try openFreshFolder()
    }

    override func tearDown() async throws {
        settings.dataRootURL = nil
        SessionSearch.setEncryptionLocked(false)
        SessionSearch.index = SearchIndex()   // AppModel pointed it at this test's folder
        appModel = nil
        manager = nil
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    /// A readable folder with one session in it, open in the app.
    private func openFreshFolder() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("EncryptionConversionTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let settings = AppSettings(defaults: defaults)
        settings.dataRootURL = root
        self.settings = settings
        relaunch()
        let store = try XCTUnwrap(appModel.store)
        patient = try store.createPatient(name: "Dana Cole")
        session = try store.createSession(for: patient)
        try store.saveTranscript("hello transcript", for: patient, session: session)
        try store.saveNote("a progress note", for: patient, session: session, format: .soap)
        try store.saveSummary("a short summary", for: patient, session: session)   // the note wrote one too
        try audio.write(to: store.micRecordingURL(for: patient, session: session))
        XCTAssertTrue(appModel.saveNote(sessionID: session.id, text: "private note"))
        appModel.refreshPatients()
    }

    private func relaunch() {
        let settings = self.settings!
        manager = EncryptionManager(
            dataRootProvider: { settings.dataRootURL }, deviceKeys: ProcessMemoryDeviceKeyStore(), defaults: defaults)
        appModel = AppModel(settings: settings, encryption: manager, spotlightIndexer: NoSpotlight())
    }

    private func turnOn() async throws {
        let result = try await manager.enable(passphrase: Self.passphrase, iterations: 100_000)
        XCTAssertTrue(result.isComplete)
    }

    private func untilConverting() async {
        for _ in 0..<1000 where !manager.isConverting { await Task.yield() }
        XCTAssertTrue(manager.isConverting)
    }

    private func untilConverted() async throws {
        for _ in 0..<6000 where manager.isConverting { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(manager.isConverting)
    }

    private var sessionDir: URL { Store(root: root, openDatabaseIfMissing: false).sessionDir(for: patient, session: session) }

    /// Nothing sealed, or nothing readable, is left anywhere the app writes, and it all reads back.
    private func assertEverything(sealed: Bool, _ what: String = "", file: StaticString = #filePath, line: UInt = #line) throws {
        if sealed {
            XCTAssertFalse(DataMigrator.holdsPlaintext(root: root), "something was left readable \(what)", file: file, line: line)
        } else {
            let scan = DataMigrator.scanForSealedItems(root: root)
            XCTAssertEqual(scan.sealed + scan.unchecked, [], what, file: file, line: line)
        }
        let store = try XCTUnwrap(appModel.store, file: file, line: line)
        XCTAssertEqual(store.transcript(for: patient, session: session), "hello transcript", what, file: file, line: line)
        XCTAssertEqual(store.summary(for: patient, session: session), "a short summary", what, file: file, line: line)
        XCTAssertEqual(appModel.commentStore?.note(sessionID: session.id), "private note", what, file: file, line: line)
        let copy = try store.readableRecording(at: store.micRecordingURL(for: patient, session: session))
        defer { if copy.isTemporary { PrivateStaging.remove(copy.url) } }
        XCTAssertEqual(try Data(contentsOf: copy.url), audio, what, file: file, line: line)
    }

    // MARK: Progress, off the main thread

    func testTurningEncryptionOffTellsHowFarItIsAndLeavesTheMainThreadFree() async throws {
        try await turnOn()
        var seen: [EncryptionManager.Conversion] = []
        let watcher = manager.$conversion.sink { if let conversion = $0 { seen.append(conversion) } }
        defer { watcher.cancel() }
        let held = WriteUnderWay(through: manager.protector)
        let manager = self.manager!
        let turningOff = Task { @MainActor in try await manager.disable() }
        await untilConverting()

        // The main actor does other things while the conversion is under way.
        for _ in 0..<5 { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertTrue(manager.isConverting)
        XCTAssertEqual(manager.conversion, EncryptionManager.Conversion(step: .checking, fraction: 0))
        XCTAssertEqual(appModel.patients, [], "no name stays listed behind the cover")

        held.release()
        try await turningOff.value
        XCTAssertEqual(manager.state, .disabled)
        XCTAssertNil(manager.conversion)
        var steps: [EncryptionManager.Conversion.Step] = []
        for conversion in seen where steps.last != conversion.step { steps.append(conversion.step) }
        XCTAssertEqual(steps, [.checking, .decrypting, .finishing])
        let decrypting = seen.filter { $0.step == .decrypting }.map(\.fraction)
        XCTAssertEqual(decrypting, decrypting.sorted(), "it never goes back")
        XCTAssertEqual(decrypting.last, 1)
        try assertEverything(sealed: false)
        XCTAssertEqual(appModel.patients.map(\.name), ["Dana Cole"], "the folder is open again")
    }

    func testTurningEncryptionOnTellsHowFarItIs() async throws {
        var seen: [EncryptionManager.Conversion] = []
        let watcher = manager.$conversion.sink { if let conversion = $0 { seen.append(conversion) } }
        defer { watcher.cancel() }
        try await turnOn()
        XCTAssertTrue(seen.allSatisfy { $0.step == .encrypting })
        XCTAssertEqual(seen.last?.fraction, 1)
        XCTAssertEqual(manager.state, .unlocked)
        try assertEverything(sealed: true)
    }

    // MARK: Writes around it

    /// Sealed with the key that is about to go, and in place only after the conversion began.
    func testAWriteUnderWayWhenEncryptionIsTurnedOffIsDecryptedToo() async throws {
        try await turnOn()
        let late = sessionDir.appendingPathComponent(Store.noteFileName(for: .narrative))
        let sealed = try manager.protector.seal(Data("a late note".utf8))
        let held = WriteUnderWay(through: manager.protector) { try SecureFS.write(sealed, to: late) }
        let manager = self.manager!
        let turningOff = Task { @MainActor in try await manager.disable() }
        await untilConverting()
        XCTAssertTrue(Keystore.exists(at: root))
        held.release()
        try await turningOff.value

        XCTAssertEqual(try String(contentsOf: late, encoding: .utf8), "a late note")
        try assertEverything(sealed: false)
    }

    func testAWriteUnderWayWhenEncryptionIsTurnedOnIsSealedToo() async throws {
        let late = sessionDir.appendingPathComponent(Store.noteFileName(for: .narrative))
        let held = WriteUnderWay(through: manager.protector) { try SecureFS.write(Data("a late note".utf8), to: late) }
        let manager = self.manager!
        let turningOn = Task { @MainActor in
            try await manager.enable(passphrase: Self.passphrase, iterations: 100_000)
        }
        await untilConverting()
        held.release()
        _ = try await turningOn.value

        XCTAssertTrue(DataCipher.isEnvelope(try Data(contentsOf: late)))
        XCTAssertEqual(try manager.protector.string(contentsOf: late), "a late note")
        try assertEverything(sealed: true)
    }

    /// Whoever could write before is refused while it runs, whichever way it goes:
    /// the stores, the database, what the recorder and an import use, and any store made meanwhile.
    private func assertWritesAreRefused(through before: FileProtector, _ store: Store, _ comments: CommentStore) throws {
        let new = try XCTUnwrap(appModel.store)
        for (store, comments) in [(store, comments), (new, try XCTUnwrap(appModel.commentStore))] {
            XCTAssertTrue(store.isLocked)
            XCTAssertThrowsError(try store.save(patient)) {
                XCTAssertEqual($0 as? FileProtector.ProtectorError, .converting)
            }
            XCTAssertThrowsError(try store.saveTranscript("changed", for: patient, session: session))
            XCTAssertThrowsError(try store.saveNote("changed", for: patient, session: session, format: .soap))
            XCTAssertThrowsError(try store.deletePatient(patient))
            XCTAssertFalse(comments.saveNote(sessionID: session.id, text: "changed"))
            XCTAssertNil(comments.addComment(sessionID: session.id, quotedText: "hello", body: "changed"))
            XCTAssertFalse(comments.saveSessionChat([ChatMessage(role: .user, text: "changed")], sessionID: session.id))
        }
        let recording = root.deletingLastPathComponent().appendingPathComponent("staged-\(UUID().uuidString).caf")
        try audio.write(to: recording)
        defer { try? FileManager.default.removeItem(at: recording) }
        let destination = sessionDir.appendingPathComponent("call.caf")
        for protector in [before, manager.protector, appModel.currentProtector] {
            XCTAssertThrowsError(try protector.sealLargeFile(from: recording, to: destination)) {
                XCTAssertEqual($0 as? FileProtector.ProtectorError, .converting)
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recording.path), "the staged recording stays")
        XCTAssertFalse(SessionSearch.mayOpenIndex, "no search index is written")
    }

    func testNothingElseWritesWhileEncryptionIsTurnedOff() async throws {
        try await turnOn()
        let before = manager.protector
        let store = try XCTUnwrap(appModel.store), comments = try XCTUnwrap(appModel.commentStore)
        let held = WriteUnderWay(through: before)
        let manager = self.manager!
        let turningOff = Task { @MainActor in try await manager.disable() }
        await untilConverting()
        try assertWritesAreRefused(through: before, store, comments)
        held.release()
        try await turningOff.value
        XCTAssertThrowsError(try store.saveTranscript("changed", for: patient, session: session), "nor afterwards, with the old key")
        try assertEverything(sealed: false)
    }

    func testNothingElseWritesWhileEncryptionIsTurnedOn() async throws {
        let before = manager.protector
        let store = try XCTUnwrap(appModel.store), comments = try XCTUnwrap(appModel.commentStore)
        let held = WriteUnderWay(through: before)
        let manager = self.manager!
        let turningOn = Task { @MainActor in
            try await manager.enable(passphrase: Self.passphrase, iterations: 100_000)
        }
        await untilConverting()
        try assertWritesAreRefused(through: before, store, comments)
        held.release()
        _ = try await turningOn.value
        XCTAssertThrowsError(try store.saveTranscript("changed", for: patient, session: session), "nor afterwards, in the clear")
        try assertEverything(sealed: true)
    }

    // MARK: Everything else waits

    func testEveryOtherActionIsRefusedPlainlyMeanwhile() async throws {
        try await turnOn()
        let refusal = "Aletheia is encrypting or decrypting your data folder. Wait until it has finished, then try again."
        let held = WriteUnderWay(through: manager.protector)
        let manager = self.manager!
        let turningOff = Task { @MainActor in try await manager.disable() }
        await untilConverting()

        func assertRefused(_ what: String, _ action: () throws -> Void) {
            XCTAssertThrowsError(try action(), what) { XCTAssertEqual($0.localizedDescription, refusal, what) }
        }
        do { try await manager.disable(); XCTFail("a second conversion") } catch {
            XCTAssertEqual(error.localizedDescription, refusal)
        }
        do { try await manager.enable(passphrase: Self.passphrase); XCTFail("a second conversion") } catch {
            XCTAssertEqual(error.localizedDescription, refusal)
        }
        assertRefused("passphrase") { try manager.changePassphrase(current: Self.passphrase, new: "another-passphrase-2") }
        assertRefused("recovery key") { try manager.replaceRecoveryKey() }
        assertRefused("second passphrase") { try manager.addRecoveryPassphrase("another-passphrase-2") }
        assertRefused("unlock") { try manager.unlock(passphrase: Self.passphrase) }
        assertRefused("unlock") { try manager.unlock(recoveryKey: "a few words") }
        assertRefused("profile") { try appModel.savePatient(id: patient.id) { $0.name = "Changed" } }
        manager.lock()
        manager.refreshState()
        XCTAssertTrue(manager.isConverting, "a lock waits for it")

        let backup = await appModel.backUpNow(to: root.deletingLastPathComponent())
        XCTAssertEqual(backup, .failed(refusal))
        XCTAssertNil(appModel.addPatient(name: "Someone New"))
        XCTAssertEqual(appModel.errorMessage, refusal)
        XCTAssertNil(appModel.startNewSession(for: patient))

        let recorder = SessionRecorder(stagingDirectoryURL: root.appendingPathComponent("staging"))
        recorder.folderRefusal = { manager.conversionRefusal }
        XCTAssertEqual(recorder.startRefusal(), refusal)
        XCTAssertEqual(recorder.newRecordingRefusal, refusal, "an import asks the same")

        let storeBefore = appModel.store
        appModel.reopenStore()
        XCTAssertTrue(appModel.store === storeBefore, "the stores aren't built again until it is over")

        held.release()
        try await turningOff.value
        XCTAssertNil(manager.conversionRefusal)
        XCTAssertNil(recorder.startRefusal())
        try assertEverything(sealed: false)
    }

    /// What only the composition root decides.
    func testTheAppWiresTheRefusals() throws {
        let app = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/App/AletheiaApp.swift"), encoding: .utf8)
        for needle in [
            "recorder.folderRefusal = { [weak encryption] in encryption?.conversionRefusal }",
            "encryption?.conversionRefusal ?? DataFolderChange.refusal(",
            "?? PatientDeletionPolicy.refusal(",
            "locked: (appLock?.isLocked ?? true) || (encryption?.isConverting ?? false)",
            "(exports?.isRunning ?? false) || (appModel?.isBackingUp ?? false)",
            "encryption.isAnotherCopyRunning = { LeftoverDownloads.anotherCopyIsRunning }",
        ] {
            XCTAssertTrue(app.contains(needle), "missing \(needle)")
        }
    }

    func testTheKeyDropsOnceAConversionThatTheAppLockedInIsOver() async throws {
        let appLock = AppLock(settings: settings, canAuthenticate: { true }, lockRequired: { true })
        appLock.simulateUnlockedForTesting()
        defer { SessionSearch.setAppLocked(false) }
        let manager = self.manager!
        appLock.onLock = { manager.lock() }
        appLock.observeBackgroundWork(
            busy: { manager.isConverting }, changes: manager.objectWillChange.eraseToAnyPublisher())
        let held = WriteUnderWay(through: manager.protector)
        let turningOn = Task { @MainActor in
            try await manager.enable(passphrase: Self.passphrase, iterations: 100_000)
        }
        await untilConverting()
        appLock.lockIfEnabled()
        XCTAssertTrue(appLock.isLocked, "the lock covers the windows at once")
        XCTAssertTrue(manager.isConverting)
        held.release()
        let result = try await turningOn.value
        XCTAssertTrue(result.isComplete)
        for _ in 0..<500 where manager.isUnlocked { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(manager.state, .lockedNeedsPassphrase)
        XCTAssertNil(manager.protector.heldKey)
    }

    // MARK: Failures and interruptions

    /// The failure comes after everything was decrypted.
    func testAFailureInTheMiddleSealsWhatWasDecrypted() async throws {
        try await turnOn()
        let stray = sessionDir.appendingPathComponent("transcript copy.txt")
        try manager.protector.write("copied by hand", to: stray)
        var seen: [EncryptionManager.Conversion.Step] = []
        let watcher = manager.$conversion.sink { if let step = $0?.step, seen.last != step { seen.append(step) } }
        defer { watcher.cancel() }
        do { try await manager.disable(); XCTFail("expected it to be refused") } catch {
            XCTAssertEqual(manager.turnOffError, error.localizedDescription)
        }
        XCTAssertEqual(seen, [.checking, .decrypting, .finishing, .encrypting])
        XCTAssertEqual(manager.state, .unlocked)
        XCTAssertTrue(Keystore.exists(at: root))
        try assertEverything(sealed: true)
        XCTAssertTrue(appModel.saveNote(sessionID: session.id, text: "private note"), "the folder can be written again")
        XCTAssertEqual(appModel.patients.map(\.name), ["Dana Cole"])
    }

    func testQuittingStopsItAndTheNextUnlockPutsTheFolderRight() async throws {
        try await turnOn()
        let held = WriteUnderWay(through: manager.protector)
        let manager = self.manager!
        let turningOff = Task { @MainActor in try await manager.disable() }
        await untilConverting()
        let quitting = Task { @MainActor in await EncryptionShutdownJob(encryption: manager).shutDown() }
        for _ in 0..<5 { await Task.yield() }
        held.release()
        await quitting.value
        do { try await turningOff.value; XCTFail("expected it to stop") } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertTrue(manager.isConverting, "the folder stays closed until the app is gone")
        XCTAssertTrue(Keystore.exists(at: root))

        relaunch()
        XCTAssertEqual(self.manager.state, .lockedNeedsPassphrase)
        try self.manager.unlock(passphrase: Self.passphrase)
        try await untilConverted()
        XCTAssertEqual(self.manager.state, .unlocked)
        try assertEverything(sealed: true)
    }

    func testAnUnlockFinishesAnInterruptedConversionOffTheMainThread() async throws {
        try await turnOn()
        let marker = root.appendingPathComponent(EncryptionManager.markerFileName)
        try SecureFS.write(Data("converting\n".utf8), to: marker)
        DataMigrator.migrate(root: root, from: manager.protector, to: .passthrough)
        relaunch()
        try manager.unlock(passphrase: Self.passphrase)
        XCTAssertTrue(manager.isConverting, "the unlock itself doesn't wait")
        XCTAssertTrue(manager.protector.isLocked, "nothing opens before it is done")
        XCTAssertEqual(appModel.patients, [])
        try await untilConverted()
        XCTAssertEqual(manager.state, .unlocked)
        XCTAssertEqual(appModel.patients.map(\.name), ["Dana Cole"])
        try assertEverything(sealed: true)
    }

    /// A crash or a force quit after any number of files, both ways: the folder still
    /// opens with its passphrase, and is sealed throughout once it has.
    func testAConversionCutShortAnywhereIsFinishedAtTheNextUnlock() async throws {
        for reports in [0, 1, 2, 4] {
            for turningOff in [true, false] {
                let what = "\(turningOff ? "turning off" : "turning on"), cut short after \(reports)"
                try? FileManager.default.removeItem(at: root)
                try openFreshFolder()
                let marker = root.appendingPathComponent(EncryptionManager.markerFileName)
                let result: DataMigrator.Result
                if turningOff {
                    try await turnOn()
                    try SecureFS.write(Data("converting\n".utf8), to: marker)
                    result = DataMigrator.migrate(
                        root: root, from: manager.protector, to: .passthrough, monitor: StopAfter.monitor(reports: reports))
                } else {
                    let (keystore, key) = try Keystore.create(passphrase: Self.passphrase, iterations: 100_000)
                    try keystore.write(to: root)
                    try SecureFS.write(Data("converting\n".utf8), to: marker)
                    result = DataMigrator.migrate(
                        root: root, from: .passthrough, to: FileProtector(key: key), monitor: StopAfter.monitor(reports: reports))
                }
                XCTAssertTrue(result.wasStopped, what)
                XCTAssertFalse(result.isComplete, what)
                XCTAssertEqual(result.converted, reports, what)

                relaunch()
                XCTAssertEqual(manager.state, .lockedNeedsPassphrase, what)
                try manager.unlock(passphrase: Self.passphrase)
                try await untilConverted()
                XCTAssertEqual(manager.state, .unlocked, what)
                XCTAssertEqual(try Data(contentsOf: marker), Data("1\n".utf8), what)
                try assertEverything(sealed: true, what)
            }
        }
    }

    /// Written with the key the lock took away, and in place only after the unlock.
    func testAnUnlockWaitsForAWriteThatBeganBeforeTheLock() async throws {
        try await turnOn()
        let transcript = sessionDir.appendingPathComponent("transcript.txt")
        let sealed = try manager.protector.seal(Data("hello transcript".utf8))
        let held = WriteUnderWay(through: manager.protector) { try SecureFS.write(sealed, to: transcript) }
        manager.lock()
        try SecureFS.write(Data("an older transcript".utf8), to: transcript)
        try SecureFS.write(Data("converting\n".utf8), to: root.appendingPathComponent(EncryptionManager.markerFileName))
        try manager.unlock(passphrase: Self.passphrase)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(manager.isConverting, "it waits for the write")
        XCTAssertEqual(try Data(contentsOf: transcript), Data("an older transcript".utf8), "and has converted nothing yet")
        held.release()
        try await untilConverted()
        try assertEverything(sealed: true)
    }

    /// A turn-on that is cut short leaves the copies of the readable database it would have removed.
    func testTheNextUnlockRemovesTheReadableCopiesATurnOnLeft() async throws {
        let marker = root.appendingPathComponent(EncryptionManager.markerFileName)
        let snapshots = DatabaseSnapshotManager(root: root)
        let day = Date(timeIntervalSince1970: 1_700_000_000)
        let readable = try XCTUnwrap(snapshots.makeSnapshot(
            of: try XCTUnwrap(appModel.commentStore), reason: "manual", at: day))
        let halfWritten = snapshots.directory.appendingPathComponent("20231116-000000-pre-encryption-change.sqlite")
        try Data(repeating: 0x41, count: 8192).write(to: halfWritten)
        let (keystore, key) = try Keystore.create(passphrase: Self.passphrase, iterations: 100_000)
        try keystore.write(to: root)
        try SecureFS.write(Data("converting\n".utf8), to: marker)
        let result = DataMigrator.migrate(
            root: root, from: .passthrough, to: FileProtector(key: key), monitor: StopAfter.monitor(reports: 1))
        XCTAssertTrue(result.wasStopped)
        XCTAssertEqual(snapshots.snapshots().count, 2, "still there")

        relaunch()
        try manager.unlock(passphrase: Self.passphrase)
        try await untilConverted()
        XCTAssertEqual(snapshots.snapshots(), [])
        XCTAssertEqual(try Data(contentsOf: marker), Data("1\n".utf8))
        try assertEverything(sealed: true)

        // Cut short with everything sealed and only the copy still to go. A sealed one stays.
        let sealed = try XCTUnwrap(snapshots.makeSnapshot(
            of: try XCTUnwrap(appModel.commentStore), reason: "sealed", at: day))
        let plain = root.deletingLastPathComponent().appendingPathComponent("plain-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: plain) }
        let comments = try XCTUnwrap(CommentStore(root: plain))
        XCTAssertTrue(comments.saveNote(sessionID: session.id, text: "private note"))
        XCTAssertTrue(comments.snapshot(to: readable))
        try SecureFS.write(Data("converting\n".utf8), to: marker)
        relaunch()
        try manager.unlock(passphrase: Self.passphrase)
        try await untilConverted()
        XCTAssertEqual(snapshots.snapshots().map(\.lastPathComponent), [sealed.lastPathComponent])
        try assertEverything(sealed: true)
    }

    // MARK: A second copy of the app

    func testNothingIsConvertedWhileASecondCopyOfTheAppIsOpen() async throws {
        manager.isAnotherCopyRunning = { true }
        do { try await manager.enable(passphrase: Self.passphrase); XCTFail("expected it to be refused") } catch {
            XCTAssertEqual(error as? EncryptionManager.ManagerError, .openTwice)
        }
        XCTAssertFalse(Keystore.exists(at: root))
        XCTAssertEqual(manager.state, .disabled)

        manager.isAnotherCopyRunning = { false }
        try await turnOn()
        manager.isAnotherCopyRunning = { true }
        do { try await manager.disable(); XCTFail("expected it to be refused") } catch {
            XCTAssertEqual(error as? EncryptionManager.ManagerError, .openTwice)
        }
        XCTAssertEqual(manager.state, .unlocked)
        try assertEverything(sealed: true)
    }

    /// It may have sealed something after the last look through the folder, so the key stays.
    func testTheKeyIsKeptWhenASecondCopyOpensMeanwhile() async throws {
        try await turnOn()
        var asked = 0
        manager.isAnotherCopyRunning = {
            asked += 1
            return asked > 1
        }
        do { try await manager.disable(); XCTFail("expected it to be refused") } catch {
            XCTAssertEqual(error as? EncryptionManager.ManagerError, .openTwice)
        }
        XCTAssertTrue(Keystore.exists(at: root))
        XCTAssertEqual(manager.state, .unlocked)
        try assertEverything(sealed: true)
    }

    func testASecondCopyDoesNotOpenAFolderThatIsBeingConverted() async throws {
        try await turnOn()
        try manager.rememberOnDevice()
        try SecureFS.write(Data("converting\n".utf8), to: root.appendingPathComponent(EncryptionManager.markerFileName))
        manager.lock()
        manager.isAnotherCopyRunning = { true }
        XCTAssertThrowsError(try manager.unlock(passphrase: Self.passphrase)) {
            XCTAssertEqual($0 as? EncryptionManager.ManagerError, .openTwice)
        }
        manager.autoUnlockFromDevice()
        XCTAssertEqual(manager.state, .lockedNeedsPassphrase)

        manager.isAnotherCopyRunning = { false }
        manager.autoUnlockFromDevice()
        try await untilConverted()
        XCTAssertEqual(manager.state, .unlocked)
        try assertEverything(sealed: true)
    }

    /// Once the keystore is gone there is nothing left to finish.
    func testAFolderWhoseKeystoreIsGoneOpensInTheClear() async throws {
        try await turnOn()
        try await manager.disable()
        relaunch()
        XCTAssertEqual(manager.state, .disabled)
        XCTAssertFalse(manager.isConverting)
        try assertEverything(sealed: false)
    }
}
