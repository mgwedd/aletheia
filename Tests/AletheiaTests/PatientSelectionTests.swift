import XCTest
@testable import Aletheia

/// Which patient the main window shows as the list of patients changes.
final class PatientSelectionTests: XCTestCase {
    private let first = UUID()
    private let second = UUID()
    private let session = UUID()

    private func next(
        current: UUID?, openPage: AppNavigator.OpenPage? = nil, heldPage: AppNavigator.OpenPage? = nil,
        listed: [UUID], locked: Bool = false
    ) -> PatientSelection {
        PatientSelection.next(
            current: current, openPage: openPage, heldPage: heldPage, patientIDs: listed, folderLocked: locked)
    }

    func testAnEncryptedFolderComesBackToTheSamePatientAndSession() {
        let page = AppNavigator.OpenPage(patientID: second, sessionID: session)
        let locked = next(current: second, openPage: page, listed: [], locked: true)
        XCTAssertEqual(locked, PatientSelection(heldPage: page), "nobody is shown while locked")

        // A refresh while still locked keeps the place.
        let still = next(current: nil, openPage: page, heldPage: locked.heldPage, listed: [], locked: true)
        XCTAssertEqual(still, locked)

        let unlocked = next(current: nil, openPage: page, heldPage: still.heldPage, listed: [first, second])
        XCTAssertEqual(unlocked, PatientSelection(patientID: second, sessionID: session))
    }

    func testAPageOfAnotherPatientIsNotHeld() {
        let stale = AppNavigator.OpenPage(patientID: first, sessionID: session)
        let locked = next(current: second, openPage: stale, listed: [], locked: true)
        XCTAssertEqual(locked.heldPage, AppNavigator.OpenPage(patientID: second))
    }

    func testAHeldPatientWhoIsGoneFallsBackToTheFirst() {
        let page = AppNavigator.OpenPage(patientID: second, sessionID: session)
        XCTAssertEqual(next(current: nil, heldPage: page, listed: [first]), PatientSelection(patientID: first))
    }

    func testDeletingTheSelectedPatientStillSelectsTheFirstRemaining() {
        let page = AppNavigator.OpenPage(patientID: second, sessionID: session)
        XCTAssertEqual(next(current: second, openPage: page, listed: [first]), PatientSelection(patientID: first))
        XCTAssertEqual(next(current: second, openPage: page, listed: []), PatientSelection())
    }

    func testASelectionThatIsStillListedStays() {
        XCTAssertEqual(next(current: second, listed: [first, second]), PatientSelection(patientID: second))
        XCTAssertEqual(next(current: nil, listed: [first, second]), PatientSelection(patientID: first))
    }
}
