import Foundation

/// Which patient the main window shows after the list of patients changed.
struct PatientSelection: Equatable {
    var patientID: UUID?
    /// The page to come back to, held (as ids) while the encrypted folder is locked.
    var heldPage: AppNavigator.OpenPage?
    /// The session to open again on that page.
    var sessionID: UUID?

    /// - Parameters:
    ///   - current: the patient selected so far.
    ///   - openPage: the page last on screen.
    ///   - heldPage: what the last call returned.
    ///   - folderLocked: no patient can be read, so an empty list says nothing
    ///     about who still exists.
    static func next(
        current: UUID?, openPage: AppNavigator.OpenPage?, heldPage: AppNavigator.OpenPage?,
        patientIDs: [UUID], folderLocked: Bool
    ) -> PatientSelection {
        if folderLocked {
            guard let current else { return PatientSelection(heldPage: heldPage) }
            let page = openPage?.patientID == current ? openPage : nil
            return PatientSelection(heldPage: page ?? AppNavigator.OpenPage(patientID: current))
        }
        if let current, patientIDs.contains(current) { return PatientSelection(patientID: current) }
        if let heldPage, patientIDs.contains(heldPage.patientID) {
            return PatientSelection(patientID: heldPage.patientID, sessionID: heldPage.sessionID)
        }
        return PatientSelection(patientID: patientIDs.first)
    }
}
