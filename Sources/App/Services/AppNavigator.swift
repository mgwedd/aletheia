import Foundation

/// A small shared bus for navigation requested from outside the normal UI —
/// principally App Intents (Siri/Shortcuts). An intent sets `pendingPatientID`
/// and `RootView` observes it to select that patient.
@MainActor
final class AppNavigator: ObservableObject {
    static let shared = AppNavigator()

    @Published var pendingPatientID: UUID?

    /// A session to open once its patient is on screen (set by global search or Spotlight).
    /// `PatientDetailView` consumes it when its patient matches.
    struct PendingSession: Equatable {
        let patientID: UUID
        let sessionID: UUID?
        let sessionFolderName: String?
        let initialTab: SessionTab?
        let initialNoteFormat: ProgressNoteFormat?
        let initialShowingMyNotes: Bool
        let initialFocusedCommentID: String?
        /// A search match to scroll to and flash (a transcript or note hit).
        let initialSearchFocus: SearchMatchFocus?

        init(
            patientID: UUID,
            sessionID: UUID? = nil,
            sessionFolderName: String? = nil,
            initialTab: SessionTab? = nil,
            initialNoteFormat: ProgressNoteFormat? = nil,
            initialShowingMyNotes: Bool = false,
            initialFocusedCommentID: String? = nil,
            initialSearchFocus: SearchMatchFocus? = nil
        ) {
            self.patientID = patientID
            self.sessionID = sessionID
            self.sessionFolderName = sessionFolderName
            self.initialTab = initialTab
            self.initialNoteFormat = initialNoteFormat
            self.initialShowingMyNotes = initialShowingMyNotes
            self.initialFocusedCommentID = initialFocusedCommentID
            self.initialSearchFocus = initialSearchFocus
        }
    }

    @Published var pendingSession: PendingSession?

    /// The patient page on screen and the session open on it, by id only, so an
    /// encrypted folder comes back where it was after a lock (`PatientSelection`).
    struct OpenPage: Equatable {
        let patientID: UUID
        var sessionID: UUID? = nil
    }

    var openPage: OpenPage?

    /// Something to show inside Settings once its window is up (set by the
    /// Doctor's fix buttons). `SettingsView` consumes it.
    @Published var pendingSettings: SettingsRequest?

    /// A key from an `aletheia://license` link, waiting in the license key field
    /// for the user to check and install. `LicenseEntryView` takes it.
    @Published var offeredLicenseKey: String?

    private init() {}

    /// Puts the key from a license link in the license key field. False (and
    /// nothing changes) for any other link.
    @discardableResult
    func offerLicenseKey(from url: URL) -> Bool {
        guard let key = LicenseLink.keyText(from: url) else { return false }
        offeredLicenseKey = key
        return true
    }

    /// Takes (and clears) the offered key, so only one field shows it.
    func takeOfferedLicenseKey() -> String? {
        defer { offeredLicenseKey = nil }
        return offeredLicenseKey
    }

    func requestSettings(_ request: SettingsRequest) {
        pendingSettings = request
    }

    /// Takes (and clears) the pending Settings request, so only one Settings
    /// view acts on it.
    func takeSettingsRequest() -> SettingsRequest? {
        defer { pendingSettings = nil }
        return pendingSettings
    }

    /// Asks the patient view for `patientID` to select a session. The caller
    /// selects the patient itself; this only carries the session through.
    func requestOpenSession(
        patientID: UUID,
        sessionID: UUID? = nil,
        sessionFolderName: String? = nil,
        initialTab: SessionTab? = nil,
        initialNoteFormat: ProgressNoteFormat? = nil,
        initialShowingMyNotes: Bool = false,
        initialFocusedCommentID: String? = nil,
        initialSearchFocus: SearchMatchFocus? = nil
    ) {
        pendingSession = PendingSession(
            patientID: patientID,
            sessionID: sessionID,
            sessionFolderName: sessionFolderName,
            initialTab: initialTab,
            initialNoteFormat: initialNoteFormat,
            initialShowingMyNotes: initialShowingMyNotes,
            initialFocusedCommentID: initialFocusedCommentID,
            initialSearchFocus: initialSearchFocus
        )
    }

    func requestOpen(patientID: UUID) {
        pendingPatientID = patientID
    }

    /// Opens a patient at one of their sessions.
    func requestOpen(patientID: UUID, sessionID: UUID) {
        requestOpen(patientID: patientID)
        requestOpenSession(patientID: patientID, sessionID: sessionID)
    }

    /// Opens the target of a Spotlight hit. Session hits open the owning patient
    /// and request selecting the matched session; patient hits open the patient directly.
    func open(_ route: SpotlightRoute) {
        switch route {
        case .patient(let id):
            requestOpen(patientID: id)
        case .session(let patientID, let folderName):
            requestOpen(patientID: patientID)
            requestOpenSession(patientID: patientID, sessionFolderName: folderName)
        }
    }
}

extension AppNavigator.PendingSession {
    /// The session this asks for, or nil when `sessions` doesn't hold it.
    func target(in sessions: [SessionRecord]) -> SessionRecord? {
        sessions.first { session in
            if let sessionID, session.id == sessionID { return true }
            if let sessionFolderName, session.folderName == sessionFolderName { return true }
            return false
        }
    }
}

/// Where a navigation asked a session to open (its tab, note format, comment or
/// match), kept with that session so no other one opens there.
struct SessionTarget: Equatable {
    let sessionID: UUID
    let request: AppNavigator.PendingSession

    static func request(_ target: SessionTarget?, for sessionID: UUID) -> AppNavigator.PendingSession? {
        guard let target, target.sessionID == sessionID else { return nil }
        return target.request
    }
}

/// A part of Settings that something outside it asks to have shown.
enum SettingsRequest: Equatable {
    /// The Setup Assistant sheet (opened from the General pane).
    case setupAssistant
    /// The recordings set aside because their session couldn't be found.
    case setAsideRecordings
    /// The License pane.
    case license
    /// Export All Records, in the Backups pane.
    case exportAllRecords
    /// A pane, with nothing more to open in it.
    case pane(SettingsPane)

    /// The pane that holds what is being asked for.
    var pane: SettingsPane {
        switch self {
        case .setupAssistant: return .general
        case .setAsideRecordings: return .setAsideRecordings
        case .license: return .license
        case .exportAllRecords: return .backups
        case .pane(let pane): return pane
        }
    }
}
