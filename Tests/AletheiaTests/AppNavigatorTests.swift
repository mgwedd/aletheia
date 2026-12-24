import XCTest
@testable import Aletheia

@MainActor
final class AppNavigatorTests: XCTestCase {
    func testRequestOpenUpdatesPendingPatientID() {
        let navigator = AppNavigator.shared
        let patientID = UUID()
        navigator.requestOpen(patientID: patientID)
        XCTAssertEqual(navigator.pendingPatientID, patientID)
    }

    func testOpenSpotlightPatientRoute() {
        let navigator = AppNavigator.shared
        let patientID = UUID()
        navigator.open(.patient(patientID))
        XCTAssertEqual(navigator.pendingPatientID, patientID)
    }

    func testOpenSpotlightSessionRoute() {
        let navigator = AppNavigator.shared
        let patientID = UUID()
        let folderName = "2026-09-30_Session"
        navigator.open(.session(patientID: patientID, folderName: folderName))
        XCTAssertEqual(navigator.pendingPatientID, patientID)
        XCTAssertEqual(navigator.pendingSession?.patientID, patientID)
        XCTAssertEqual(navigator.pendingSession?.sessionFolderName, folderName)
        navigator.pendingSession = nil
    }

    func testRequestOpenSessionCarriesPatientAndSession() {
        let navigator = AppNavigator.shared
        let patientID = UUID()
        let sessionID = UUID()
        navigator.requestOpenSession(patientID: patientID, sessionID: sessionID)
        XCTAssertEqual(navigator.pendingSession, AppNavigator.PendingSession(patientID: patientID, sessionID: sessionID))
        navigator.pendingSession = nil
    }

    func testRequestOpenSessionWithInitialTabAndNoteFormat() {
        let navigator = AppNavigator.shared
        let patientID = UUID()
        let sessionID = UUID()
        navigator.requestOpenSession(
            patientID: patientID,
            sessionID: sessionID,
            initialTab: .notes,
            initialNoteFormat: .soap
        )
        XCTAssertEqual(navigator.pendingSession?.initialTab, .notes)
        XCTAssertEqual(navigator.pendingSession?.initialNoteFormat, .soap)
        XCTAssertFalse(navigator.pendingSession?.initialShowingMyNotes ?? true)
        navigator.pendingSession = nil
    }

    func testRequestOpenSessionWithFocusedComment() {
        let navigator = AppNavigator.shared
        let patientID = UUID()
        let sessionID = UUID()
        navigator.requestOpenSession(
            patientID: patientID,
            sessionID: sessionID,
            initialTab: .transcript,
            initialFocusedCommentID: "comment-abc"
        )
        XCTAssertEqual(navigator.pendingSession?.initialTab, .transcript)
        XCTAssertEqual(navigator.pendingSession?.initialFocusedCommentID, "comment-abc")
        XCTAssertNil(navigator.pendingSession?.initialSearchFocus)
        navigator.pendingSession = nil
    }

    func testRequestOpenSessionAtASearchMatch() {
        let navigator = AppNavigator.shared
        let focus = SearchMatchFocus(query: "garden", passage: 4)
        navigator.requestOpenSession(patientID: UUID(), sessionID: UUID(), initialTab: .transcript, initialSearchFocus: focus)
        XCTAssertEqual(navigator.pendingSession?.initialSearchFocus, focus)
        navigator.pendingSession = nil
    }

    func testRequestOpenSessionWithShowingMyNotes() {
        let navigator = AppNavigator.shared
        let patientID = UUID()
        let sessionID = UUID()
        navigator.requestOpenSession(
            patientID: patientID,
            sessionID: sessionID,
            initialTab: .notes,
            initialShowingMyNotes: true
        )
        XCTAssertEqual(navigator.pendingSession?.initialTab, .notes)
        XCTAssertTrue(navigator.pendingSession?.initialShowingMyNotes ?? false)
        navigator.pendingSession = nil
    }

    func testOpeningARecordingAsksForItsPatientAndItsSession() {
        let navigator = AppNavigator.shared
        let patientID = UUID()
        let sessionID = UUID()
        navigator.requestOpen(patientID: patientID, sessionID: sessionID)
        XCTAssertEqual(navigator.pendingPatientID, patientID)
        XCTAssertEqual(navigator.pendingSession, AppNavigator.PendingSession(patientID: patientID, sessionID: sessionID))
        navigator.pendingPatientID = nil
        navigator.pendingSession = nil
    }

    // MARK: - The session a request is for

    func testARequestFindsItsSessionOnceTheListHoldsIt() {
        let patientID = UUID()
        let older = SessionRecord(patientId: patientID, folderName: "2026-09-30_Session")
        let started = SessionRecord(patientId: patientID, folderName: "2026-10-01_Session")
        let request = AppNavigator.PendingSession(patientID: patientID, sessionID: started.id)
        XCTAssertNil(request.target(in: [older]), "started from the menu bar, not listed yet")
        XCTAssertEqual(request.target(in: [started, older])?.id, started.id)

        let byFolder = AppNavigator.PendingSession(patientID: patientID, sessionFolderName: older.folderName)
        XCTAssertEqual(byFolder.target(in: [started, older])?.id, older.id)
        XCTAssertNil(AppNavigator.PendingSession(patientID: patientID).target(in: [started, older]))
    }

    func testATargetAppliesToItsOwnSessionOnly() {
        let sessionID = UUID()
        let request = AppNavigator.PendingSession(
            patientID: UUID(), sessionID: sessionID, initialTab: .notes, initialShowingMyNotes: true)
        let target = SessionTarget(sessionID: sessionID, request: request)
        XCTAssertEqual(SessionTarget.request(target, for: sessionID), request)
        XCTAssertNil(SessionTarget.request(target, for: UUID()), "a session picked afterwards opens as usual")
        XCTAssertNil(SessionTarget.request(nil, for: sessionID))
    }

    // MARK: - Settings requests

    func testSettingsRequestIsTakenOnceThenCleared() {
        let navigator = AppNavigator.shared
        navigator.pendingSettings = nil
        navigator.requestSettings(.setupAssistant)
        XCTAssertEqual(navigator.pendingSettings, .setupAssistant)
        XCTAssertEqual(navigator.takeSettingsRequest(), .setupAssistant)
        XCTAssertNil(navigator.pendingSettings)
        XCTAssertNil(navigator.takeSettingsRequest())
    }

    func testTakingWithNothingPendingReturnsNil() {
        let navigator = AppNavigator.shared
        navigator.pendingSettings = nil
        XCTAssertNil(navigator.takeSettingsRequest())
    }

    func testSetupAssistantRequestOpensTheGeneralPane() {
        // The Setup Assistant button lives in the General pane.
        XCTAssertEqual(SettingsRequest.setupAssistant.pane, .general)
    }
}

final class DoctorActionRouteTests: XCTestCase {
    func testSetupAssistantOpensSettingsAtTheAssistant() {
        XCTAssertEqual(DoctorAction.setupAssistant.route, .settings(.setupAssistant))
    }

    func testOpenSettingsOpensSettingsWithoutARequest() {
        XCTAssertEqual(DoctorAction.openSettings.route, .settings(nil))
    }

    /// "Open Settings" on a Doctor row shows that check's pane, not whichever
    /// pane Settings was last left on.
    func testDoctorOpenSettingsShowsTheChecksPane() {
        func pane(_ id: String) -> DoctorActionRoute? {
            DoctorCheck(id: id, category: .tools, title: "", status: .warning, detail: "", action: .openSettings).actionRoute
        }
        XCTAssertEqual(pane("encryption.appLock"), .settings(.pane(.security)))
        XCTAssertEqual(pane("records.auditLog"), .settings(.pane(.security)))
        XCTAssertEqual(pane("backups.timeMachine"), .settings(.pane(.backups)))
        XCTAssertEqual(pane("tools.whisperFile"), .settings(.pane(.ai)))
        XCTAssertEqual(pane("dataFolder.present"), .settings(.pane(.general)))
        XCTAssertEqual(SettingsRequest.pane(.security).pane, .security)
        let setup = DoctorCheck(id: "tools.builtInModel", category: .tools, title: "", status: .warning, detail: "", action: .setupAssistant)
        XCTAssertEqual(setup.actionRoute, .settings(.setupAssistant))
    }

    func testOtherActionsRoute() {
        XCTAssertEqual(DoctorAction.openSystemSettings.route, .systemSettings)
        XCTAssertEqual(DoctorAction.reviewRecords.route, .reviewRecords)
        XCTAssertEqual(DoctorAction.checkForUpdates.route, .updateCheck)
    }

    /// The Doctor once sent AppKit selectors nothing handled, so its buttons
    /// did nothing. Every action now resolves to a route the view handles;
    /// `DoctorAction.route` is an exhaustive switch, so a new action must add one.
    func testEveryActionHasARoute() {
        let all: [DoctorAction] = [.openSettings, .openSystemSettings, .reviewRecords, .setupAssistant, .checkForUpdates]
        // No two actions share a route (openSettings and setupAssistant differ by their request).
        XCTAssertEqual(Set(all.map { "\($0.route)" }).count, all.count)
    }
}
