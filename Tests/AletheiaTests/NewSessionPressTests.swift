import XCTest
@testable import Aletheia

/// New session on a patient's page: a double click makes one session.
@MainActor
final class NewSessionPressTests: XCTestCase {
    private struct NoopSpotlight: SpotlightIndexing {
        func replaceIndex(with entries: [SpotlightEntry]) {}
        func clear() {}
    }

    func testASecondPressOfNewSessionIsIgnoredForTenSeconds() throws {
        let suite = "NewSessionPressTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let settings = AppSettings(defaults: defaults)
        settings.dataRootURL = root
        let model = AppModel(
            settings: settings,
            encryption: EncryptionManager(dataRootProvider: { root }, defaults: defaults, autoUnlockAtLaunch: false),
            spotlightIndexer: NoopSpotlight())
        model.diskProbe = FixtureDisk()
        let jane = try XCTUnwrap(model.addPatient(name: "Jane Doe"))
        let adam = try XCTUnwrap(model.addPatient(name: "Adam Lee"))
        let now = Date(timeIntervalSince1970: 1_767_225_600)

        XCTAssertNotNil(try model.pressNewSession(for: jane, now: now))
        XCTAssertNil(try model.pressNewSession(for: jane, now: now.addingTimeInterval(9.9)))
        XCTAssertNotNil(try model.pressNewSession(for: adam, now: now.addingTimeInterval(1)), "another patient's")
        // Ignored presses don't push the wait back.
        XCTAssertNotNil(try model.pressNewSession(for: jane, now: now.addingTimeInterval(10)))
        XCTAssertEqual(try model.store?.listSessions(for: jane).count, 2)
    }
}
