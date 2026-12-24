import XCTest
@testable import Aletheia

final class StoreSchemaTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private var metaURL: URL {
        tempRoot.appendingPathComponent(DataSchema.metadataFileName)
    }

    private func writeMeta(version: Int) throws {
        let data = try JSONEncoder().encode(StoreMetadata(schemaVersion: version, lastWrittenBy: "test"))
        try data.write(to: metaURL)
    }

    private func readMetaVersion() throws -> Int {
        let data = try Data(contentsOf: metaURL)
        return try JSONDecoder().decode(StoreMetadata.self, from: data).schemaVersion
    }

    func testFreshFolderIsStampedAtCurrentVersion() throws {
        let store = Store(root: tempRoot)
        XCTAssertEqual(store.schemaCompatibility, .ok)
        XCTAssertTrue(FileManager.default.fileExists(atPath: metaURL.path))
        XCTAssertEqual(try readMetaVersion(), DataSchema.currentVersion)
    }

    func testNewerDataIsFlaggedAndNotRewritten() throws {
        try writeMeta(version: DataSchema.currentVersion + 5)
        let store = Store(root: tempRoot)
        XCTAssertEqual(
            store.schemaCompatibility,
            .needsNewerApp(dataVersion: DataSchema.currentVersion + 5, appVersion: DataSchema.currentVersion)
        )
        // Must NOT have downgraded the stamp — that would risk clobbering
        // data written by a newer app.
        XCTAssertEqual(try readMetaVersion(), DataSchema.currentVersion + 5)
    }

    func testOlderDataIsUpgradedAndRestamped() throws {
        try writeMeta(version: 0)
        let store = Store(root: tempRoot)
        XCTAssertEqual(store.schemaCompatibility, .upgraded(fromVersion: 0))
        XCTAssertEqual(try readMetaVersion(), DataSchema.currentVersion)
    }

    func testSameVersionIsOk() throws {
        try writeMeta(version: DataSchema.currentVersion)
        let store = Store(root: tempRoot)
        XCTAssertEqual(store.schemaCompatibility, .ok)
    }

    func testReconcileDoesNotDisturbPatientData() throws {
        let store = Store(root: tempRoot)
        _ = try store.createPatient(name: "Jane Doe")
        // Re-opening the same folder still lists the patient and stays ok.
        let reopened = Store(root: tempRoot)
        XCTAssertEqual(reopened.schemaCompatibility, .ok)
        XCTAssertEqual(try reopened.listPatients().map(\.name), ["Jane Doe"])
    }

    // MARK: - A folder from a newer version

    /// Every file under Patients/, the stamp and the database, by path.
    private func contents() throws -> [String: Data] {
        var found: [String: Data] = [:]
        for name in try FileManager.default.subpathsOfDirectory(atPath: tempRoot.path)
        where name.hasPrefix("Patients/") || name == DataSchema.metadataFileName || name == "Aletheia.sqlite" {
            let url = tempRoot.appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            found[name] = isDirectory.boolValue ? Data() : try Data(contentsOf: url)
        }
        return found
    }

    private func assertRefused(_ what: String, _ work: () throws -> Void) {
        XCTAssertThrowsError(try work(), what) {
            XCTAssertEqual($0 as? FileProtector.ProtectorError, .folderNeedsNewerApp, what)
        }
    }

    func testAFolderFromANewerVersionIsReadAndNeverWritten() throws {
        let sessionID: UUID
        do {
            let writer = Store(root: tempRoot)
            let patient = try writer.createPatient(name: "Jane Doe")
            let session = try writer.createSession(for: patient)
            sessionID = session.id
            try writer.saveTranscript("Therapist: hello.", for: patient, session: session)
            try writer.saveNote("S: calm", for: patient, session: session, format: .soap)
            try writer.signNote(for: patient, session: session, format: .soap)
            try Data("audio".utf8).write(to: writer.micRecordingURL(for: patient, session: session))
            try JSONEncoder.aletheia.encode([ChatMessage(role: .user, text: "legacy")])
                .write(to: writer.sessionDir(for: patient, session: session).appendingPathComponent("chat.json"))
            XCTAssertTrue(try XCTUnwrap(CommentStore(root: tempRoot)).saveNote(sessionID: sessionID, text: "private"))
        }
        try writeMeta(version: DataSchema.currentVersion + 1)
        let before = try contents()

        let comments = try CommentStore(opening: tempRoot)
        let store = Store(root: tempRoot, commentStore: comments)
        let patient = try XCTUnwrap(try store.listPatients().first)
        let session = try XCTUnwrap(try store.listSessions(for: patient).first)
        XCTAssertEqual(store.transcript(for: patient, session: session), "Therapist: hello.")
        XCTAssertEqual(try comments.readNote(sessionID: sessionID), "private")
        XCTAssertEqual(store.loadSessionChat(for: patient, session: session), [], "a legacy chat waits for the newer version")

        assertRefused("add a patient") { _ = try store.createPatient(name: "Sam Lee") }
        assertRefused("save a patient") { try store.save(patient) }
        assertRefused("delete a patient") { try store.deletePatient(patient) }
        assertRefused("add a session") { _ = try store.createSession(for: patient) }
        assertRefused("save a summary") { try store.saveSummary("x", for: patient, session: session) }
        assertRefused("save a note") { try store.saveNote("x", for: patient, session: session, format: .dap) }
        assertRefused("restore a note") {
            _ = try store.restorePreviousNote(for: patient, session: session, format: .soap)
        }
        assertRefused("reopen a note") { try store.reopenSignedNote(for: patient, session: session, format: .soap) }
        assertRefused("delete audio") {
            try store.deleteRecordings(for: patient, session: session, includingStaged: false)
        }
        XCTAssertFalse(comments.saveNote(sessionID: sessionID, text: "replaced"))
        XCTAssertNil(comments.addComment(sessionID: sessionID, quotedText: "", body: "x"))
        XCTAssertThrowsError(try store.saveChatThread(ChatThread(title: "t"), for: patient))

        XCTAssertEqual(try contents(), before)
    }

    func testAFolderFromANewerVersionWithoutADatabaseGetsNone() throws {
        try writeMeta(version: DataSchema.currentVersion + 1)
        XCTAssertThrowsError(try CommentStore(opening: tempRoot)) {
            XCTAssertEqual(($0 as? DatabaseOpenFailure)?.kind, .schemaNewerThanApp)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: CommentStore.databaseURL(root: tempRoot).path))
    }
}
