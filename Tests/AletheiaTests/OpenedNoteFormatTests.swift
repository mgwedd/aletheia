import XCTest
@testable import Aletheia

/// A session opened at a note in some format shows that format without changing
/// the default the next automatic note is written in.
@MainActor
final class OpenedNoteFormatTests: XCTestCase {
    private struct NoopSpotlight: SpotlightIndexing {
        func replaceIndex(with entries: [SpotlightEntry]) {}
        func clear() {}
    }

    func testTheFormatASessionWasOpenedAtLeavesTheDefaultAlone() throws {
        let suite = "OpenedNoteFormatTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let settings = AppSettings(defaults: defaults)
        settings.dataRootURL = root
        settings.progressNoteFormat = .dap
        let appModel = AppModel(
            settings: settings,
            encryption: EncryptionManager(dataRootProvider: { root }, defaults: defaults, autoUnlockAtLaunch: false),
            spotlightIndexer: NoopSpotlight())
        let store = try XCTUnwrap(appModel.store)
        let patient = try store.createPatient(name: "Jane Doe")
        let session = try store.createSession(for: patient)
        try store.saveNote("The SOAP note.", for: patient, session: session, format: .soap)
        try store.saveNote("The DAP note.", for: patient, session: session, format: .dap)
        let note = SessionNoteModel()
        note.configure(
            appModel: appModel, integrations: Integrations(settings: settings), settings: settings,
            patient: patient, session: session, material: SessionInputs())

        note.openedFormat = .soap
        note.showSaved(for: note.shownFormat)

        XCTAssertEqual(note.summaryText, "The SOAP note.")
        XCTAssertEqual(settings.progressNoteFormat, .dap)
        // What the pane does next is about the note it shows.
        note.beginEditing()
        note.noteDraft = "The SOAP note, edited."
        note.saveEdited()
        XCTAssertEqual(store.note(for: patient, session: session, format: .soap), "The SOAP note, edited.")
        XCTAssertEqual(store.note(for: patient, session: session, format: .dap), "The DAP note.")

        // Picking a format in the pane ends it.
        note.openedFormat = nil
        XCTAssertEqual(note.shownFormat, .dap)
    }

    /// Everything about the note on screen reads the shown format; only the
    /// format picker writes the app-wide one.
    func testTheNotePaneReadsTheShownFormat() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/App")
        func uses(_ file: String) throws -> [String] {
            try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
                .components(separatedBy: .newlines)
                .filter { $0.contains("settings.progressNoteFormat") }
                .map { $0.trimmingCharacters(in: .whitespaces) }
        }
        XCTAssertEqual(try uses("Services/SessionAI/SessionNoteModel.swift"), [
            "var shownFormat: ProgressNoteFormat { openedFormat ?? settings.progressNoteFormat }",
        ])
        XCTAssertEqual(try uses("Views/SessionDetailView.swift"), [
            "private var shownFormat: ProgressNoteFormat { note.openedFormat ?? settings.progressNoteFormat }",
            "settings.progressNoteFormat = format",
        ])
    }
}
