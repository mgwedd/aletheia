#if DEBUG
import XCTest
@testable import Aletheia

private struct NoSpotlight: SpotlightIndexing {
    func replaceIndex(with entries: [SpotlightEntry]) {}
    func clear() {}
}

private final class PostedNotifications: AppNotifying, @unchecked Sendable {
    private let lock = NSLock()
    private var posted: [AppNotificationContent] = []
    var contents: [AppNotificationContent] { lock.lock(); defer { lock.unlock() }; return posted }
    func requestAuthorization() async {}
    func post(_ content: AppNotificationContent) async { lock.lock(); posted.append(content); lock.unlock() }
}

/// A note is signed, edited and regenerated as the text the clinician is
/// looking at, also when another run saves a new one while the session is open,
/// and is written from the client's profile as it is now.
@MainActor
final class SessionNoteReviewTests: XCTestCase {
    private var root: URL!
    private var suite = ""
    private var settings: AppSettings!
    private var appModel: AppModel!
    private var engine: ScriptedModel!
    private var notifier: PostedNotifications!
    private var integrations: Integrations!
    private var store: Store!
    private var patient: Patient!
    private var session: SessionRecord!
    private var alerts: [String] = []

    override func setUp() async throws {
        try XCTSkipUnless(LlamaRuntime.isBuilt, "llama runtime not linked")
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "note-review-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        settings = AppSettings(defaults: defaults)
        settings.dataRootURL = root
        settings.progressNoteFormat = .soap
        settings.llamaModel = .medgemma15_4b
        let folder = root!
        let encryption = EncryptionManager(
            dataRootProvider: { folder }, deviceKeys: ProcessMemoryDeviceKeyStore(), defaults: defaults)
        appModel = AppModel(
            settings: settings, encryption: encryption, spotlightIndexer: NoSpotlight(),
            featureRegistry: .compose(tier: .dev, from: FeatureRegistry.allModules))
        engine = ScriptedModel()
        notifier = PostedNotifications()
        integrations = Integrations(settings: settings, engine: engine, notifier: notifier)
        store = try XCTUnwrap(appModel.store)
        patient = try store.createPatient(name: "Dana Cole")
        session = try store.createSession(for: patient)
        try store.saveTranscript("[00:01] You: How was the week?\n[00:05] Client: Busy.", for: patient, session: session)
        alerts = []
    }

    override func tearDown() async throws {
        guard root != nil else { return }
        engine.releaseEverything()
        await integrations.inferenceQueue.shutDown()
        UnsavedNoteDrafts.forgetAll()
        settings.dataRootURL = nil
        SessionSearch.index = SearchIndex()   // AppModel pointed it at this test's folder
        integrations = nil
        store = nil
        appModel = nil
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    /// The session's Notes pane, as a screen that has just opened shows it.
    private func openPane() throws -> SessionNoteModel {
        let pane = SessionNoteModel()
        pane.configure(
            appModel: appModel, integrations: integrations, settings: settings,
            patient: patient, session: session, material: try inputs())
        pane.alert = { [weak self] alert in
            if case .message(let text) = alert { self?.alerts.append(text) } else { self?.alerts.append("engine") }
        }
        pane.showSaved(for: .soap)
        return pane
    }

    private func inputs() throws -> SessionInputs {
        let inputs = SessionInputs()
        inputs.transcriptText = try XCTUnwrap(try store.readTranscript(for: patient, session: session))
        return inputs
    }

    private func saveGenerated(_ text: String, transcript: String? = nil, coverage: String? = nil) throws {
        try store.saveGeneratedNote(
            text, for: patient, session: session, format: .soap, generatedFromTranscript: transcript, coverage: coverage)
    }

    private var savedNote: String? { store.note(for: patient, session: session, format: .soap) }

    private func signature() throws -> SignedNote? {
        try store.signatureRecord(for: patient, session: session, format: .soap)
    }

    private func waitFor(_ what: String, until condition: () -> Bool) async throws {
        for _ in 0..<1_000 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), "never happened: \(what)")
    }

    // MARK: Signing

    func testSignRefusesWhenTheSavedNoteIsNotTheOneOnScreen() throws {
        try saveGenerated("S: calm")
        let pane = try openPane()
        try saveGenerated("S: tearful")

        pane.requestSign(transcriptHasUnsavedEdits: false)
        pane.sign()

        XCTAssertNil(try signature(), "nothing is signed")
        XCTAssertEqual(pane.summaryText, "S: tearful", "the saved note is shown to be read")
        XCTAssertEqual(alerts, [NoteWords.changedBeforeSigning])

        pane.requestSign(transcriptHasUnsavedEdits: false)
        pane.sign()
        XCTAssertEqual(try signature()?.sha256, NoteLifecycle.sha256Hex("S: tearful"))
        XCTAssertTrue(pane.noteLocked)
    }

    /// The pane was left while its note was being written, and opened again.
    func testANoteFinishedByAnEarlierScreenShowsAndHoldsTheButtonsUntilThen() async throws {
        try saveGenerated("S: calm")
        engine.add(.init(marker: nil, answer: .writesThenHolds("## Subjective\nTearful."), once: false))
        let first = try openPane()
        first.generate()
        try await waitFor("the note to start") { self.engine.heldCount == 1 }
        XCTAssertFalse(first.isWrittenElsewhere, "its own run")

        let second = try openPane()
        XCTAssertEqual(second.summaryText, "S: calm")
        XCTAssertTrue(second.isWrittenElsewhere)
        // Sign note… pressed just before the new note lands.
        second.requestSign(transcriptHasUnsavedEdits: false)

        engine.release()
        try await waitFor("the queue to empty") { self.integrations.inferenceQueue.running == nil }

        XCTAssertEqual(savedNote?.contains("Tearful."), true)
        XCTAssertEqual(second.summaryText, savedNote)
        XCTAssertFalse(second.isWrittenElsewhere)
        second.sign()
        XCTAssertNil(try signature(), "the question was asked about the earlier text")
        XCTAssertEqual(alerts, [NoteWords.changedBeforeSigning])
    }

    func testANoteInAnotherFormatOrSessionLeavesThePaneAlone() throws {
        try saveGenerated("S: calm")
        let pane = try openPane()
        try saveGenerated("S: tearful")
        let other = try store.createSession(for: patient)

        integrations.noteReady.announce(patient: patient, session: session, format: .dap)
        integrations.noteReady.announce(patient: patient, session: other, format: .soap)
        integrations.noteReady.announce(patient: patient, session: session, format: .soap, ready: false)
        XCTAssertEqual(pane.summaryText, "S: calm")

        integrations.noteReady.announce(patient: patient, session: session, format: .soap)
        XCTAssertEqual(pane.summaryText, "S: tearful")
    }

    // MARK: Editing

    func testAnEditOfAnEarlierTextIsNotSavedAndStaysInTheEditor() throws {
        try saveGenerated("S: calm")
        let pane = try openPane()
        pane.beginEditing()
        pane.noteDraft = "S: calm and rested"
        try saveGenerated("S: tearful")
        integrations.noteReady.announce(patient: patient, session: session, format: .soap)

        XCTAssertFalse(pane.saveEdited())

        XCTAssertEqual(savedNote, "S: tearful")
        XCTAssertTrue(pane.isEditingNote)
        XCTAssertEqual(pane.noteDraft, "S: calm and rested")
        XCTAssertEqual(alerts, [NoteWords.changedWhileEditing])

        pane.cancelEditing()
        XCTAssertFalse(pane.isEditingNote)
        XCTAssertEqual(pane.summaryText, "S: tearful")
    }

    func testEditsKeptWhileAwayRememberTheTextTheyStartedFrom() throws {
        try saveGenerated("S: calm")
        let pane = try openPane()
        pane.beginEditing()
        pane.noteDraft = "S: calm and rested"
        pane.keepUnsavedEdit()
        try saveGenerated("S: tearful")

        // The closed screen is still around when a note lands: it leaves the edits alone.
        pane.isEditingNote = false
        pane.hasLeftScreen = true
        integrations.noteReady.announce(patient: patient, session: session, format: .soap)
        XCTAssertFalse(pane.isEditingNote)

        let reopened = try openPane()
        XCTAssertEqual(reopened.noteDraft, "S: calm and rested")
        XCTAssertFalse(reopened.saveEdited())
        XCTAssertEqual(savedNote, "S: tearful")
    }

    // MARK: Regenerating and restoring

    func testRegenerateAsksForAnEditedNoteAndWaitsForTheEditor() throws {
        try saveGenerated("S: calm", transcript: "an earlier transcript")
        try store.saveEditedNote("S: my words", for: patient, session: session, format: .soap)
        let pane = try openPane()
        XCTAssertTrue(pane.noteIsOutdated)

        pane.beginEditing()
        pane.requestGenerate()
        XCTAssertFalse(pane.confirmRegenerate, "nothing happens while editing")
        pane.cancelEditing()
        pane.requestGenerate()

        XCTAssertTrue(pane.confirmRegenerate)
        XCTAssertEqual(engine.startedCount, 0)
        XCTAssertEqual(savedNote, "S: my words")
    }

    /// The Outdated message's button follows the same rules as Regenerate.
    func testTheOutdatedBannerUsesTheSameRegenerate() throws {
        let view = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/App/Views/SessionDetailView.swift"), encoding: .utf8)
        let banner = try XCTUnwrap(view.components(separatedBy: "OutdatedNoteBanner(").dropFirst().first?.prefix(200))
        XCTAssertTrue(banner.contains("note.requestGenerate()"))
        XCTAssertTrue(banner.contains("!isEditingNote"))
    }

    func testRestorePreviousShowsThatVersionsOwnCoverageAndOutdatedState() throws {
        let transcript = try inputs().transcriptText
        try saveGenerated("S: calm", transcript: "an earlier transcript", coverage: "Read: the earlier transcript.")
        try store.saveEditedNote("S: my words", for: patient, session: session, format: .soap)
        try saveGenerated("S: tearful", transcript: transcript)
        let pane = try openPane()
        XCTAssertFalse(pane.noteIsOutdated)

        pane.restorePrevious()
        XCTAssertEqual(pane.summaryText, "S: my words")
        XCTAssertEqual(pane.noteCoverage, "Read: the earlier transcript.")
        XCTAssertTrue(pane.noteIsOutdated)

        pane.restorePrevious()
        XCTAssertEqual(pane.summaryText, "S: tearful")
        XCTAssertNil(pane.noteCoverage)
        XCTAssertFalse(pane.noteIsOutdated)
    }

    // MARK: Failing after the session was closed

    func testAFailureAfterLeavingIsAnnouncedWithoutTheName() async throws {
        engine.add(.init(marker: nil, answer: .fails(LocalLLMEngineError.generationFailed("It broke off.")), once: false))
        let pane = try openPane()
        pane.generate()
        pane.hasLeftScreen = true
        try await waitFor("the notification") { !self.notifier.contents.isEmpty }

        XCTAssertEqual(alerts, [], "no alert on a screen that is gone")
        XCTAssertEqual(integrations.noteReady.notice?.isReady, false)
        XCTAssertEqual(integrations.noteReady.notice?.title, "SOAP note didn't finish")
        let posted = try XCTUnwrap(notifier.contents.first)
        XCTAssertEqual(posted.title, "Summary needs attention")
        XCTAssertFalse(posted.body.contains("Dana"), posted.body)
    }

    func testNothingIsAnnouncedForAPatientDeletedSince() async throws {
        engine.add(.init(marker: nil, answer: .writesThenHolds("## Subjective\nTearful."), once: false))
        let pane = try openPane()
        pane.generate()
        try await waitFor("the note to start") { self.engine.heldCount == 1 }
        pane.hasLeftScreen = true
        _ = try store.deletePatient(patient, stagingRoot: root.appendingPathComponent("staging", isDirectory: true))

        engine.release()
        try await waitFor("the queue to empty") { self.integrations.inferenceQueue.running == nil }

        XCTAssertNil(integrations.noteReady.notice)
        XCTAssertEqual(notifier.contents.count, 0)
    }

    // MARK: The profile

    /// The profile is edited after the screen opened.
    private func changeTheHistory(to text: String) {
        var changed = patient!
        changed.clinicalHistory = text
        appModel.patients = [changed]
    }

    func testANoteIsWrittenFromTheCurrentProfile() async throws {
        let pane = try openPane()
        changeTheHistory(to: "Moved to a new city in spring.")

        pane.generate()
        try await waitFor("the note to be saved") { self.savedNote != nil }

        XCTAssertEqual(engine.requestTexts.last?.contains("Moved to a new city in spring."), true)
    }

    func testASessionAnswerUsesTheCurrentProfile() async throws {
        let chat = SessionChatModel()
        chat.configure(
            appModel: appModel, integrations: integrations, settings: settings,
            patient: patient, session: session, material: try inputs())
        changeTheHistory(to: "Moved to a new city in spring.")

        chat.send("How was the week?")
        try await waitFor("the answer") { !chat.isSending }

        XCTAssertEqual(engine.requestTexts.last?.contains("Moved to a new city in spring."), true)
    }

    func testAPatientAnswerUsesTheCurrentProfile() async throws {
        let chat = PatientChatModel()
        chat.configure(appModel: appModel, integrations: integrations, settings: settings, patient: patient)
        chat.reloadThreads()
        changeTheHistory(to: "Moved to a new city in spring.")

        chat.send("How was the week?")
        try await waitFor("the answer") { !chat.isSending }

        XCTAssertTrue(engine.requestTexts.contains { $0.contains("Moved to a new city in spring.") })
    }
}
#endif
