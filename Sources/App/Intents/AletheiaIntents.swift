// Siri / Shortcuts (App Intents) is a `.dev`-tier feature, compiled out of the
// production and preview builds. App Intents can't be gated at runtime — the
// shortcut metadata is extracted at build time and `AppShortcutsBuilder` rejects
// conditionals (`ambiguous use of 'buildOptional'`) — so the entire surface is
// excluded from the binary with `#if ALETHEIA_DEV`. See BuildTier /
// AppIntentsFeatureModule.
#if ALETHEIA_DEV
import AppIntents

/// Thrown by an intent that was asked to open a record while the app is locked.
enum LockedError: Error, CustomLocalizedStringResourceConvertible {
    case locked
    var localizedStringResource: LocalizedStringResource { "Aletheia is locked. Unlock it first." }
}

/// "Show today's sessions" — read-only, returns spoken/displayed dialog.
struct ShowTodaysSessionsIntent: AppIntent {
    static var title: LocalizedStringResource = "Show Today's Sessions"
    static var description = IntentDescription("Lists the therapy sessions recorded today.")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard !SystemSurfaceAccess.isLocked else {
            return .result(dialog: "Aletheia is locked. Unlock it first.")
        }
        guard !AppSettings.shared.dataFolderUnavailable else {
            return .result(dialog: "\(DataFolderUnavailable.title). Open Aletheia to try it again.")
        }
        let items = SessionQueries.todaysSessions(store: SessionQueries.currentStore())
        guard !items.isEmpty else {
            return .result(dialog: "You have no sessions recorded today.")
        }
        let names = items.map(\.label.text).joined(separator: ", ")
        let count = items.count
        return .result(dialog: "You have \(count) session\(count == 1 ? "" : "s") today: \(names).")
    }
}

/// "Open [patient]" — brings the app forward on that patient.
struct OpenPatientIntent: AppIntent {
    static var title: LocalizedStringResource = "Open Patient"
    static var description = IntentDescription("Opens Aletheia to a patient.")
    static var openAppWhenRun = true

    @Parameter(title: "Patient")
    var patient: PatientEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        guard !SystemSurfaceAccess.isLocked else { throw LockedError.locked }
        AppNavigator.shared.requestOpen(patientID: patient.id)
        return .result()
    }
}

/// "New session for [patient]" — creates the session folder and opens the
/// patient so she just has to press Record.
struct NewSessionIntent: AppIntent {
    static var title: LocalizedStringResource = "New Session"
    static var description = IntentDescription("Starts a new session for a patient.")
    static var openAppWhenRun = true

    @Parameter(title: "Patient")
    var patient: PatientEntity

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard !SystemSurfaceAccess.isLocked else {
            return .result(dialog: "Aletheia is locked. Unlock it first.")
        }
        guard !AppSettings.shared.dataFolderUnavailable else {
            return .result(dialog: "\(DataFolderUnavailable.title). Open Aletheia to try it again.")
        }
        guard let store = SessionQueries.currentStore() else {
            return .result(dialog: "Open Aletheia and choose a data folder first.")
        }
        let patients = (try? store.listPatients()) ?? []
        guard let match = patients.first(where: { $0.id == patient.id }) else {
            return .result(dialog: "I couldn't find that patient.")
        }
        if let root = AppSettings.shared.dataRootURL,
           !PHIEntryGate.allowsNewPHI(diskEncrypted: DiskEncryptionProbe().isDataVolumeEncrypted(root)) {
            return .result(dialog: "\(PHIEntryGate.blockedMessage)")
        }
        if let root = AppSettings.shared.dataRootURL {
            let log = AuditLog(root: root)
            store.onAudit = { action, subject, detail in _ = try? log.record(action, subjectID: subject, detail: detail) }
        }
        _ = try store.createSession(for: match)
        AppNavigator.shared.requestOpen(patientID: match.id)
        return .result(dialog: "Started a new session.")
    }
}

struct AletheiaShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ShowTodaysSessionsIntent(),
            phrases: [
                "Show today's sessions in \(.applicationName)",
                "What sessions do I have today in \(.applicationName)"
            ],
            shortTitle: "Today's Sessions",
            systemImageName: "calendar"
        )
    }
}
#endif
