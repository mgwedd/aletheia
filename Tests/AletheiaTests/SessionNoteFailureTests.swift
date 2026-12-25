#if DEBUG
import XCTest
@testable import Aletheia

private struct NoSpotlight: SpotlightIndexing {
    func replaceIndex(with entries: [SpotlightEntry]) {}
    func clear() {}
}

private final class PostLog: AppNotifying, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var posted: Int { lock.lock(); defer { lock.unlock() }; return count }
    func requestAuthorization() async {}
    func post(_ content: AppNotificationContent) async { lock.lock(); count += 1; lock.unlock() }
}

/// What becomes of a note the model doesn't finish: one that fails part-way
/// changes nothing (NOT-020), and one cut off at the reply limit is saved with
/// a line saying so.
@MainActor
final class SessionNoteFailureTests: XCTestCase {
    private var root: URL!
    private var suite = ""
    private var settings: AppSettings!
    private var appModel: AppModel!
    private var engine: ScriptedModel!
    private var notifier: PostLog!
    private var integrations: Integrations!
    private var patient: Patient!
    private var session: SessionRecord!
    private var alerts: [AIAlert] = []

    override func setUp() async throws {
        try XCTSkipUnless(LlamaRuntime.isBuilt, "llama runtime not linked")
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "note-failure-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        settings = AppSettings(defaults: defaults)
        settings.dataRootURL = root
        settings.progressNoteFormat = .soap
        let folder = root!
        let encryption = EncryptionManager(
            dataRootProvider: { folder }, deviceKeys: ProcessMemoryDeviceKeyStore(), defaults: defaults)
        appModel = AppModel(
            settings: settings, encryption: encryption, spotlightIndexer: NoSpotlight(),
            featureRegistry: .compose(tier: .dev, from: FeatureRegistry.allModules))
        engine = ScriptedModel()
        notifier = PostLog()
        integrations = Integrations(settings: settings, engine: engine, notifier: notifier)
        let store = try XCTUnwrap(appModel.store)
        patient = try store.createPatient(name: "Dana Cole")
        session = try store.createSession(for: patient)
        try store.saveTranscript("[00:01] You: How was the week?\n[00:05] Client: Busy.", for: patient, session: session)
        alerts = []
    }

    override func tearDown() async throws {
        guard root != nil else { return }
        settings.dataRootURL = nil
        SessionSearch.index = SearchIndex()   // AppModel pointed it at this test's folder
        integrations = nil
        appModel = nil
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    private func pane() throws -> SessionNoteModel {
        let inputs = SessionInputs()
        inputs.transcriptText = try XCTUnwrap(try appModel.store?.readTranscript(for: patient, session: session))
        let pane = SessionNoteModel()
        pane.configure(
            appModel: appModel, integrations: integrations, settings: settings,
            patient: patient, session: session, material: inputs)
        pane.alert = { [weak self] in self?.alerts.append($0) }
        pane.showSaved(for: .soap)
        return pane
    }

    private func generateAndWait(_ pane: SessionNoteModel) async throws {
        pane.generate()
        for _ in 0..<1_000 where pane.runner.isQueued || pane.runner.isStreaming {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(pane.runner.isQueued || pane.runner.isStreaming, "the run never ended")
    }

    func testAFailurePartWayKeepsTheSavedNote() async throws {
        let store = try XCTUnwrap(appModel.store)
        try store.saveGeneratedNote(
            "## Subjective\nThe saved note.", for: patient, session: session, format: .soap,
            generatedFromTranscript: "earlier", coverage: "Read: the earlier transcript.")
        engine.add(.init(
            marker: nil, answer: .writesThenFails("## Subjective\nHalf a", LocalLLMEngineError.generationFailed("It broke off.")),
            once: false))
        let pane = try pane()

        try await generateAndWait(pane)

        XCTAssertEqual(store.note(for: patient, session: session, format: .soap), "## Subjective\nThe saved note.")
        XCTAssertEqual(store.noteCoverage(for: patient, session: session, format: .soap), "Read: the earlier transcript.")
        XCTAssertEqual(pane.summaryText, "## Subjective\nThe saved note.")
        XCTAssertEqual(pane.noteCoverage, "Read: the earlier transcript.")
        XCTAssertEqual(alerts.count, 1)
        guard case .engine(let incident, _, _) = alerts.first else { return XCTFail("expected Try Again, got \(alerts)") }
        XCTAssertEqual(incident.problem.action, .retry)
        XCTAssertNil(integrations.noteReady.notice, "nothing is ready")
        XCTAssertEqual(notifier.posted, 0)
    }

    func testAFailurePartWayWithNoSavedNoteSavesNothing() async throws {
        engine.add(.init(
            marker: nil, answer: .writesThenFails("## Subjective\nHalf a", LocalLLMEngineError.generationFailed("It broke off.")),
            once: false))
        let pane = try pane()

        try await generateAndWait(pane)

        XCTAssertNil(appModel.store?.note(for: patient, session: session, format: .soap))
        XCTAssertEqual(pane.summaryText, "")
        XCTAssertEqual(alerts.count, 1)
    }

    func testANoteCutOffAtTheReplyLimitIsSavedWithTheLineSayingSo() async throws {
        engine.add(.init(marker: nil, answer: .writesToTheLimit("## Subjective\nThe client said the week was"), once: false))
        let pane = try pane()

        try await generateAndWait(pane)

        let store = try XCTUnwrap(appModel.store)
        XCTAssertEqual(store.note(for: patient, session: session, format: .soap)?.contains("The client said the week was"), true)
        let saved = try XCTUnwrap(store.noteCoverage(for: patient, session: session, format: .soap))
        XCTAssertTrue(saved.hasSuffix(LongSessionNote.cutOffText), saved)
        XCTAssertEqual(pane.noteCoverage, saved)
        XCTAssertTrue(alerts.isEmpty)
    }
}
#endif
