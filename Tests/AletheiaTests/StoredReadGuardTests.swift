import SQLite3
import XCTest
@testable import Aletheia

private struct NoSpotlight: SpotlightIndexing {
    func replaceIndex(with entries: [SpotlightEntry]) {}
    func clear() {}
}

/// A save never replaces a private note or a conversation that the screen saving
/// it has not read, and a read that failed never passes for "nothing there".
@MainActor
final class StoredReadGuardTests: XCTestCase {
    private var root: URL!
    private var suite = ""
    private var settings: AppSettings!
    private var appModel: AppModel!
    private var patient: Patient!
    private var session: SessionRecord!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("StoredReadGuardTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "stored-read-guard-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        settings = AppSettings(defaults: defaults)
        settings.dataRootURL = root
        let folder = root!
        let encryption = EncryptionManager(
            dataRootProvider: { folder }, deviceKeys: ProcessMemoryDeviceKeyStore(), defaults: defaults)
        appModel = AppModel(settings: settings, encryption: encryption, spotlightIndexer: NoSpotlight())
        let store = try XCTUnwrap(appModel.store)
        patient = try store.createPatient(name: "Dana Cole")
        session = try store.createSession(for: patient)
    }

    override func tearDown() async throws {
        await appModel.stopSearchSync()
        SessionSearch.index = SearchIndex()
        appModel = nil
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    private var database: CommentStore { get throws { try XCTUnwrap(appModel.commentStore) } }

    /// Takes the records table away from under the open database, or puts it back,
    /// so a read fails without the database closing.
    private func recordsAreReadable(_ readable: Bool) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(CommentStore.databaseURL(root: root).path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 5000)
        let sql = readable ? "ALTER TABLE records_aside RENAME TO records;" : "ALTER TABLE records RENAME TO records_aside;"
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }

    private func makeChat(_ inputs: SessionInputs) -> SessionChatModel {
        let chat = SessionChatModel()
        chat.configure(
            appModel: appModel, integrations: Integrations(settings: settings), settings: settings,
            patient: patient, session: session, material: inputs)
        return chat
    }

    // MARK: The database refuses

    func testANoteThatWasNotReadIsNotReplaced() throws {
        let store = try database
        XCTAssertTrue(store.saveNote(sessionID: session.id, text: "kept"))

        XCTAssertFalse(store.saveNote(sessionID: session.id, text: "typed", replacing: ""))
        XCTAssertFalse(store.saveNote(sessionID: session.id, text: "typed", replacing: "an older note"))
        XCTAssertEqual(store.note(sessionID: session.id), "kept")

        XCTAssertTrue(store.saveNote(sessionID: session.id, text: "kept, and typed", replacing: "kept"))
        XCTAssertEqual(store.note(sessionID: session.id), "kept, and typed")
    }

    func testAnEmptyNoteCanBeReplacedByAnyone() throws {
        let store = try database
        XCTAssertTrue(store.saveNote(sessionID: session.id, text: "first", replacing: ""))
        XCTAssertTrue(store.saveNote(sessionID: session.id, text: "", replacing: "first"))
        XCTAssertTrue(store.saveNote(sessionID: session.id, text: "again", replacing: "first"))
        XCTAssertEqual(store.note(sessionID: session.id), "again")
    }

    func testAConversationThatWasNotReadIsNotReplacedOrCleared() throws {
        let store = try database
        let kept = [ChatMessage(role: .user, text: "Sleep?"), ChatMessage(role: .assistant, text: "Better.")]
        XCTAssertTrue(store.saveSessionChat(kept, sessionID: session.id))
        let new = ChatMessage(role: .user, text: "Work?")

        XCTAssertFalse(store.saveSessionChat([new], sessionID: session.id, replacing: []))
        XCTAssertFalse(store.saveSessionChat([], sessionID: session.id, replacing: [new]))
        XCTAssertEqual(store.sessionChat(sessionID: session.id).map(\.text), ["Sleep?", "Better."])

        // Dates lose precision when stored, so the messages are told apart by id.
        XCTAssertTrue(store.saveSessionChat(kept + [new], sessionID: session.id, replacing: kept))
        XCTAssertEqual(store.sessionChat(sessionID: session.id).count, 3)
    }

    // MARK: A read that fails

    func testAFailedReadThrowsAndNothingIsSavedOnTopOfIt() throws {
        let store = try database
        XCTAssertTrue(store.saveNote(sessionID: session.id, text: "kept"))
        _ = store.addComment(sessionID: session.id, quotedText: "q", body: "a comment")
        try recordsAreReadable(false)

        XCTAssertThrowsError(try store.readNote(sessionID: session.id)) {
            XCTAssertEqual($0 as? DatabaseReadError, .readFailed)
        }
        XCTAssertThrowsError(try store.readComments(sessionID: session.id)) {
            XCTAssertEqual($0 as? DatabaseReadError, .readFailed)
        }
        XCTAssertThrowsError(try store.readSessionChat(sessionID: session.id))
        XCTAssertThrowsError(try store.hasChatThread(id: UUID()))
        XCTAssertFalse(store.saveNote(sessionID: session.id, text: "typed"))
        XCTAssertFalse(store.deleteChatThread(id: UUID(), patientID: patient.id), "a delete that couldn't look isn't a delete")

        try recordsAreReadable(true)
        XCTAssertEqual(try store.readNote(sessionID: session.id), "kept")
        XCTAssertEqual(try store.readComments(sessionID: session.id).map(\.body), ["a comment"])
        XCTAssertEqual(try store.readNote(sessionID: UUID()), "", "no note is not an error")
    }

    func testClearingAConversationThatCannotBeReadSaysSo() throws {
        let store = try XCTUnwrap(appModel.store)
        try store.saveSessionChat([ChatMessage(role: .user, text: "Sleep?")], for: patient, session: session)
        try recordsAreReadable(false)
        XCTAssertThrowsError(try store.clearSessionChat(for: patient, session: session))
        try recordsAreReadable(true)
        XCTAssertEqual(store.loadSessionChat(for: patient, session: session).map(\.text), ["Sleep?"])
    }

    // MARK: The open session

    /// The session was opened while the read failed, so My Notes looked empty.
    func testTypingOverANoteThatCouldNotBeReadKeepsBoth() throws {
        XCTAssertTrue(try database.saveNote(sessionID: session.id, text: "kept"))
        try recordsAreReadable(false)
        let inputs = SessionInputs()
        inputs.loadAnnotations(sessionID: session.id, from: appModel)
        XCTAssertEqual(inputs.myNotes, "")
        try recordsAreReadable(true)

        inputs.myNotes = "typed"
        inputs.saveNotes(sessionID: session.id, in: appModel)

        XCTAssertEqual(inputs.myNotes, "kept\n\ntyped")
        XCTAssertEqual(try database.note(sessionID: session.id), "kept\n\ntyped")
        XCTAssertNil(appModel.saveFailureSubject, "it was saved in the end")
    }

    func testANoteKeepsTypingOnWhatItRead() throws {
        XCTAssertTrue(try database.saveNote(sessionID: session.id, text: "kept"))
        let inputs = SessionInputs()
        inputs.loadAnnotations(sessionID: session.id, from: appModel)
        for text in ["kept a", "kept ab", "", "new"] {
            inputs.myNotes = text
            inputs.saveNotes(sessionID: session.id, in: appModel)
            XCTAssertEqual(try database.note(sessionID: session.id), text)
        }
    }

    func testCombiningTheSavedNoteWithWhatWasTyped() {
        func combined(_ saved: String, _ lastRead: String, _ typed: String) -> String {
            SessionInputs.combined(saved: saved, lastRead: lastRead, typed: typed)
        }
        XCTAssertEqual(combined("saved", "", ""), "saved", "nothing typed")
        XCTAssertEqual(combined("read", "read", "read and typed"), "read and typed", "the note it was typed on")
        XCTAssertEqual(combined("saved", "", "typed"), "saved\n\ntyped")
        XCTAssertEqual(combined("saved", "read", "read, typed"), "saved\n\n, typed", "only what was added")
        XCTAssertEqual(combined("saved", "read", "rewritten"), "saved\n\nrewritten")
        XCTAssertEqual(combined("", "read", "read, typed"), "read, typed")
        XCTAssertEqual(combined("same", "read", "same"), "same")
        XCTAssertEqual(combined("saved", "read", "read\n"), "saved")
    }

    /// Asked while the earlier conversation couldn't be read.
    func testAskingOverAConversationThatCouldNotBeReadKeepsBoth() throws {
        let store = try XCTUnwrap(appModel.store)
        try store.saveSessionChat(
            [ChatMessage(role: .user, text: "Sleep?"), ChatMessage(role: .assistant, text: "Better.")],
            for: patient, session: session)
        let inputs = SessionInputs()
        inputs.myNotes = "Ask about work."
        let chat = makeChat(inputs)
        try recordsAreReadable(false)
        chat.load()
        XCTAssertEqual(chat.messages, [])
        try recordsAreReadable(true)

        chat.send("What's in my notes?")   // answered from My Notes, with no model

        let expected = ["Sleep?", "What's in my notes?"]
        XCTAssertEqual(chat.messages.filter { $0.role == .user }.map(\.text), expected)
        XCTAssertEqual(store.loadSessionChat(for: patient, session: session).filter { $0.role == .user }.map(\.text), expected)

        chat.clear()
        XCTAssertEqual(chat.messages, [])
        XCTAssertEqual(store.loadSessionChat(for: patient, session: session), [])
    }

    func testAFailedReloadLeavesTheConversationOnScreen() throws {
        let inputs = SessionInputs()
        inputs.myNotes = "Ask about work."
        let chat = makeChat(inputs)
        chat.load()
        chat.send("What's in my notes?")
        XCTAssertEqual(chat.messages.count, 2)
        try recordsAreReadable(false)
        chat.reload()
        XCTAssertEqual(chat.messages.count, 2)
        try recordsAreReadable(true)
    }
}
