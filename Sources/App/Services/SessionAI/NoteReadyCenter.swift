import Combine
import Foundation

/// The note that has just finished writing, for the "note ready" notice the main
/// window shows wherever the therapist is (`NoteReadyToast`), or the note that
/// failed after its session was closed, when no alert would be seen. The notice
/// stays until it is opened or dismissed, the next note replaces it, or its
/// patient is gone.
@MainActor
final class NoteReadyCenter: ObservableObject {
    struct Notice: Equatable {
        let patientID: UUID
        let sessionID: UUID
        /// In the app's own window, so the full name (`PatientLabel`, `.inApp`).
        let patientName: String
        let sessionDate: Date
        let format: ProgressNoteFormat
        /// False when the note failed, so there is no new note to open.
        var isReady = true

        /// "SOAP note ready". No name, so it is safe to speak aloud.
        var title: String {
            isReady ? NoteReadyCenter.title(format: format) : NoteReadyCenter.problemTitle(format: format)
        }
        var detail: String {
            "\(patientName) · \(sessionDate.formatted(date: .abbreviated, time: .omitted))"
        }
    }

    @Published private(set) var notice: Notice?

    nonisolated static func title(format: ProgressNoteFormat) -> String { "\(format.shortName) note ready" }
    nonisolated static func problemTitle(format: ProgressNoteFormat) -> String { "\(format.shortName) note didn't finish" }
    static let problemMessage = "Open the session to try again."
    static let openButton = "Open Note"
    static let openSessionButton = "Open Session"
    static let dismissButton = "Dismiss"

    /// - ready: false for a note that failed.
    func announce(patient: Patient, session: SessionRecord, format: ProgressNoteFormat, ready: Bool = true) {
        notice = Notice(
            patientID: patient.id, sessionID: session.id,
            patientName: PatientLabel.text(for: patient, surface: .inApp,
                                           policy: .current(showFullName: false)),
            sessionDate: session.date, format: format, isReady: ready)
    }

    func dismiss() { notice = nil }

    private var watcher: AnyCancellable?

    /// Drops the notice once its patient is no longer in the open folder: deleted,
    /// or another folder was opened. A locked folder lists nobody, so there it stays.
    func watchPatients(of appModel: AppModel) {
        // `patients` publishes before it changes; look once the change has landed.
        watcher = appModel.$patients.receive(on: DispatchQueue.main).sink { [weak self, weak appModel] _ in
            guard let self, let appModel, let notice = self.notice,
                  let store = appModel.store, !store.isLocked,
                  !appModel.patients.contains(where: { $0.id == notice.patientID }) else { return }
            self.notice = nil
        }
    }

    /// Opens the note's session on its Notes tab, showing that format.
    func open() {
        guard let notice else { return }
        let navigator = AppNavigator.shared
        navigator.requestOpen(patientID: notice.patientID)
        navigator.requestOpenSession(
            patientID: notice.patientID, sessionID: notice.sessionID,
            initialTab: .notes, initialNoteFormat: notice.format)
        self.notice = nil
    }
}
