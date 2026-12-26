#if DEBUG
import XCTest
@testable import Aletheia

private struct NoSpotlight: SpotlightIndexing {
    func replaceIndex(with entries: [SpotlightEntry]) {}
    func clear() {}
}

/// A chat left while it is being answered: it is handed back until it is done,
/// and ends, with its question saved, before the data folder locks or changes.
@MainActor
final class RunningChatsTests: XCTestCase {
    private var root: URL!
    private var otherRoot: URL!
    private var suite = ""
    private var settings: AppSettings!
    private var encryption: EncryptionManager!
    private var appModel: AppModel!
    private var engine: ScriptedModel!
    private var integrations: Integrations!
    private var patient: Patient!
    private var session: SessionRecord!
    private let passphrase = "test-passphrase-1"
    private let question = "What about sleep?"

    override func setUp() async throws {
        try XCTSkipUnless(LlamaRuntime.isBuilt, "llama runtime not linked")
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        otherRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        for folder in [root!, otherRoot!] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        suite = "running-chats-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let settings = AppSettings(defaults: defaults)
        settings.dataRootURL = root
        self.settings = settings
        encryption = EncryptionManager(
            dataRootProvider: { settings.dataRootURL }, deviceKeys: ProcessMemoryDeviceKeyStore(), defaults: defaults)
        appModel = AppModel(
            settings: settings, encryption: encryption, spotlightIndexer: NoSpotlight(),
            featureRegistry: .compose(tier: .dev, from: FeatureRegistry.allModules))
        engine = ScriptedModel()
        let integrations = Integrations(settings: settings, engine: engine)
        self.integrations = integrations
        appModel.folderWillClose = { [weak integrations] in integrations?.chats.closeAll() }
        let store = try XCTUnwrap(appModel.store)
        patient = try store.createPatient(name: "Dana Cole")
        session = try store.createSession(for: patient)
        try store.saveTranscript("[00:01] You: How was the week?\n[00:05] Client: Busy.", for: patient, session: session)
    }

    override func tearDown() async throws {
        guard root != nil else { return }
        engine?.releaseEverything()
        await integrations?.inferenceQueue.shutDown()
        settings?.dataRootURL = nil
        SessionSearch.setEncryptionLocked(false)
        SessionSearch.index = SearchIndex()   // AppModel pointed it at this test's folder
        integrations = nil
        appModel = nil
        encryption = nil
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: otherRoot)
    }

    // MARK: Helpers

    /// The session's Ask tab as opening it finds it.
    private func openAsk() -> SessionChatModel {
        let inputs = SessionInputs()
        inputs.transcriptText = "[00:01] You: How was the week?\n[00:05] Client: Busy."
        let chat = integrations.chats.chat(session: session.id)
        chat.configure(
            appModel: appModel, integrations: integrations, settings: settings,
            patient: patient, session: session, material: inputs)
        chat.load()
        return chat
    }

    private func openPatientChat() -> PatientChatModel {
        let chat = integrations.chats.chat(patient: patient.id)
        chat.configure(appModel: appModel, integrations: integrations, settings: settings, patient: patient)
        chat.reloadThreads()
        return chat
    }

    private func holdTheAnswer(after text: String) {
        engine.add(.init(marker: nil, answer: .writesThenHolds(text), once: true))
    }

    private func wait(_ what: String, until condition: () -> Bool) async throws {
        for _ in 0..<1_000 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), "never happened: \(what)")
    }

    private func savedAsk() throws -> [String] {
        try XCTUnwrap(appModel.store).loadSessionChat(for: patient, session: session).map(\.text)
    }

    private func savedPatientChats() throws -> [[String]] {
        try XCTUnwrap(appModel.store).loadChatThreads(for: patient).map { $0.messages.map(\.text) }
    }

    // MARK: Leaving and coming back

    func testAChatIsHandedBackWhileItIsAnsweredAndLetGoAfterwards() async throws {
        holdTheAnswer(after: "She is sleeping")
        let chat = openAsk()
        XCTAssertFalse(integrations.chats.chat(session: session.id) === chat, "nothing is under way yet")
        chat.depth = .detailed
        chat.send(question)
        try await wait("the answer to start") { chat.messages.last?.text == "She is sleeping" }

        let back = openAsk()
        XCTAssertTrue(back === chat)
        XCTAssertEqual(back.messages.map(\.text), [question, "She is sleeping"])
        XCTAssertEqual(back.depth, .detailed)
        XCTAssertFalse(integrations.chats.chat(session: UUID()) === chat)

        engine.release()
        try await wait("the answer to finish") { !chat.isSending }
        XCTAssertFalse(integrations.chats.chat(session: session.id) === chat)
        XCTAssertEqual(try savedAsk(), [question, "She is sleeping"])
    }

    func testAQuestionThatFailsWhileAwayIsSaved() async throws {
        engine.add(.init(marker: nil, answer: .fails(LocalLLMEngineError.modelNotDownloaded), once: true))
        let chat = openAsk()
        chat.send(question)
        try await wait("the question to fail") { !chat.isSending }

        XCTAssertEqual(openAsk().messages.map(\.text), [question])
    }

    // MARK: Stopped before the first word

    func testStoppingASessionAnswerBeforeItsFirstWordSavesTheQuestionAlone() async throws {
        holdTheAnswer(after: "")
        let chat = openAsk()
        chat.send(question)
        try await wait("the model to be asked") { self.engine.startedCount == 1 }

        chat.stop()
        try await wait("the run to end") { !chat.isSending }

        XCTAssertEqual(chat.messages.map(\.text), [question])
        XCTAssertEqual(try savedAsk(), [question], "no empty answer under it")
    }

    func testStoppingAPatientAnswerBeforeItsFirstWordSavesTheQuestionAlone() async throws {
        holdTheAnswer(after: "")
        settings.patientChatEffort = .fast
        let chat = openPatientChat()
        chat.send(question)
        try await wait("the model to be asked") { self.engine.startedCount == 1 }

        chat.stop()
        try await wait("the run to end") { !chat.isSending }

        XCTAssertEqual(chat.messages.map(\.text), [question])
        XCTAssertEqual(try savedPatientChats(), [[question]])
    }

    // MARK: Nothing typed is lost

    func testAPatientQuestionThereIsNoRoomForGoesBackIntoTheBox() async throws {
        let chat = openPatientChat()
        var alerts: [String] = []
        chat.alert = { if case .message(let text) = $0 { alerts.append(text) } }
        // Longer than the largest window there is.
        let long = String(repeating: "How did she sleep? ", count: 20_000)
        chat.send(long)

        XCTAssertEqual(alerts, [PatientContextBudgetError().localizedDescription])
        XCTAssertTrue(chat.returnedQuestion == long, "the alert says to ask again, so the question has to be there")
        XCTAssertTrue(chat.messages.isEmpty)
        XCTAssertFalse(chat.isSending)
        XCTAssertEqual(engine.startedCount, 0)
    }

    // MARK: The app quits

    func testQuittingSavesTheQuestionsBeingAnsweredAndWaiting() async throws {
        holdTheAnswer(after: "She is sleeping")
        let chat = openAsk()
        chat.send(question)
        try await wait("the answer to start") { chat.messages.last?.text == "She is sleeping" }
        let waiting = openPatientChat()
        waiting.send(question)
        try await wait("the second question to queue") { !self.integrations.inferenceQueue.waiting.isEmpty }

        let quitting = ShutdownCoordinator(ledger: { nil })
        quitting.register(integrations.chats)
        quitting.register(integrations.inferenceQueue)
        let report = await quitting.shutDown()

        XCTAssertFalse(report.timedOut)
        XCTAssertEqual(try savedAsk(), [question], "the question without half an answer")
        XCTAssertEqual(try savedPatientChats(), [[question]])
    }

    func testTheAppsQuitEndsTheRunningChats() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Sources/App/Services/Shutdown/AppLifecycle.swift"),
            encoding: .utf8)
        XCTAssertTrue(source.contains("coordinator.register(integrations.chats)"))
    }

    // MARK: What the answer was read from

    /// A session too long to send whole is answered from its summary; one that
    /// was cut off is said under the answer that used it.
    func testAnAnswerFromAnUnfinishedSummarySaysSo() async throws {
        let transcript = (0..<6_000)
            .map { "[00:01] Client: Line \($0) about the week, work, errands and family plans." }
            .joined(separator: "\n")
        let store = try XCTUnwrap(appModel.store)
        try store.saveTranscript(transcript, for: patient, session: session)
        settings.sessionChatEffort = .fast

        for incomplete in [true, false] {
            try store.saveDigest(
                SessionDigest(
                    model: integrations.makeAssistantService().model, promptVersion: Prompts.digestVersion,
                    transcriptFingerprint: NoteFreshness.fingerprint(of: transcript),
                    sections: [.init(start: 0, end: 60, digest: "The week.")], sessionDigest: "The week.",
                    createdAt: Date(), incomplete: incomplete ? true : nil),
                for: patient, session: session)
            let inputs = SessionInputs()
            inputs.transcriptText = transcript
            let chat = SessionChatModel()
            chat.configure(
                appModel: appModel, integrations: integrations, settings: settings,
                patient: patient, session: session, material: inputs)
            chat.load()
            chat.send(question)
            try await wait("the answer") { !chat.isSending }

            XCTAssertEqual(chat.messages.last?.role, .assistant)
            XCTAssertEqual(chat.notices.contains(LongSessionChat.unfinishedSummaryNotice), incomplete)
            if incomplete {
                chat.messages.append(ChatMessage(role: .user, text: "And work?"))
                XCTAssertFalse(chat.notices.contains(LongSessionChat.unfinishedSummaryNotice), "only under its answer")
            }
        }
    }

    // MARK: The folder locks or changes

    func testLockingTheFolderSavesTheQuestionAndLetsTheChatGo() async throws {
        try await encryption.enable(passphrase: passphrase, iterations: 100_000)
        holdTheAnswer(after: "She is sleeping")
        let chat = openAsk()
        chat.send(question)
        try await wait("the answer to start") { chat.messages.last?.text == "She is sleeping" }

        encryption.lock()

        XCTAssertFalse(integrations.chats.chat(session: session.id) === chat)
        XCTAssertFalse(chat.isSending)
        try await wait("the run to end") { self.integrations.inferenceQueue.running == nil }
        try encryption.unlock(passphrase: passphrase)
        XCTAssertEqual(try savedAsk(), [question], "the question without half an answer")
    }

    func testLockingTheFolderSavesAPatientQuestionStillBeingSearchedFor() async throws {
        try await encryption.enable(passphrase: passphrase, iterations: 100_000)
        let chat = openPatientChat()
        chat.send(question)

        encryption.lock()

        XCTAssertFalse(integrations.chats.chat(patient: patient.id) === chat)
        XCTAssertFalse(chat.isSending)
        try encryption.unlock(passphrase: passphrase)
        XCTAssertEqual(try savedPatientChats(), [[question]])
        XCTAssertEqual(engine.startedCount, 0, "the model was asked after the lock")
    }

    func testOpeningAnotherFolderSavesTheQuestionInItsOwn() async throws {
        holdTheAnswer(after: "She is sleeping")
        let chat = openPatientChat()
        settings.patientChatEffort = .fast
        chat.send(question)
        try await wait("the answer to start") { chat.messages.last?.text == "She is sleeping" }

        settings.dataRootURL = otherRoot
        appModel.rebuildStore()

        XCTAssertFalse(integrations.chats.chat(patient: patient.id) === chat)
        engine.releaseEverything()
        try await wait("the run to end") { self.integrations.inferenceQueue.running == nil }
        XCTAssertEqual(try savedPatientChats(), [], "nothing reaches the other folder")

        settings.dataRootURL = root
        appModel.rebuildStore()
        XCTAssertEqual(try savedPatientChats(), [[question]])
    }

    /// Choosing a folder gives up the sandbox's access to the one before, so the
    /// question has to be saved by then, not when the stores are rebuilt.
    func testChoosingAnotherFolderSavesTheQuestionBeforeAccessToThisOneIsGivenUp() async throws {
        holdTheAnswer(after: "She is sleeping")
        let chat = openAsk()
        chat.send(question)
        try await wait("the answer to start") { chat.messages.last?.text == "She is sleeping" }

        settings.dataFolderChangeRefusal = { "busy" }
        try? settings.setDataRoot(otherRoot)
        XCTAssertTrue(chat.isSending, "a refused change ends nothing")

        settings.dataFolderChangeRefusal = { nil }
        // Whether this Mac grants a test the bookmark doesn't matter here.
        try? settings.setDataRoot(otherRoot)

        XCTAssertFalse(chat.isSending)
        XCTAssertFalse(integrations.chats.chat(session: session.id) === chat)
        XCTAssertEqual(try savedAsk(), [question], "saved while its own store is still the open one")
    }

    /// The folder is still the chosen one, but it may no longer hold the data:
    /// the next folder to open can be a copy with the same session in it.
    func testAFolderThatStopsBeingAllowedLetsTheChatGo() async throws {
        holdTheAnswer(after: "She is sleeping")
        let chat = openAsk()
        chat.send(question)
        try await wait("the answer to start") { chat.messages.last?.text == "She is sleeping" }

        try Data().write(to: root.appendingPathComponent(".dropbox"))
        appModel.rebuildStore()

        XCTAssertNil(appModel.store, "a synced folder isn't opened")
        XCTAssertFalse(chat.isSending)
        XCTAssertFalse(integrations.chats.chat(session: session.id) === chat)

        try FileManager.default.removeItem(at: root.appendingPathComponent(".dropbox"))
        appModel.rebuildStore()
        XCTAssertEqual(try savedAsk(), [question])
    }
}
#endif
