import SwiftUI
import UniformTypeIdentifiers

struct PatientDetailView: View {
    let patient: Patient
    /// Opens the profile editor (hosted by `RootView`, which the sidebar's
    /// context menu shares).
    let onEditProfile: (ProfileField) -> Void

    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var integrations: Integrations
    @EnvironmentObject private var transcription: TranscriptionCoordinator
    /// Shared with the session view and the menu bar, to mark the row that is
    /// being recorded right now.
    @EnvironmentObject private var recorder: SessionRecorder
    /// Carries a session chosen in global search to this patient's view.
    @ObservedObject private var navigator = AppNavigator.shared
    @State private var sessions: [SessionRecord] = []
    @State private var pendingExport: ExportConfirmation?
    /// Session folders whose `session.json` couldn't be read (left untouched).
    @State private var damagedSessions: [UnreadableEntry] = []
    /// The sessions couldn't be listed, so the list shown is from before.
    @State private var listingFailed = false
    private var visibleDamagedSessions: [UnreadableEntry] {
        damagedSessions.filter { !settings.isDamagedRecordDismissed(id: $0.id) }
    }
    /// Selection is tracked by id, not by `SessionRecord`: the record is
    /// Hashable over every field (hasTranscript, hasSummary, ...), so after a
    /// refresh() a stored copy would no longer equal the row's tag and the
    /// highlight would be lost.
    @State private var selectedSessionID: UUID?
    /// Asks the open session whether it has unsaved edits before the
    /// selection moves to another session.
    @StateObject private var editGuard = UnsavedTranscriptGuard()
    /// The selection the user asked for while edits were unsaved, held while the
    /// Save / Discard / Cancel prompt is up.
    @State private var pendingSelection: SessionSelection?
    @State private var showUnsavedPrompt = false
    /// What was unsaved when the prompt went up, for its wording.
    @State private var promptedEdits: UnsavedEdits = .transcript
    /// Where a search hit or a note-ready notice asked a session to open: only
    /// that session opens there, not one picked from the list afterwards.
    @State private var sessionTarget: SessionTarget?
    @State private var sessionNavigationToken = 0
    @Environment(\.openWindow) private var openWindow
    @EnvironmentObject private var exports: ExportJobCenter
    @State private var errorMessage: String?
    @State private var showNothingToExport = false
    /// The session list's width beside an open session, dragged by the divider; kept per window.
    @SceneStorage("patientListWidth") private var listWidth: Double = Double(PatientPageLayout.defaultListWidth)
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    /// The session pane slides in and out, and the list narrows or widens with
    /// it; with Reduce Motion the change is instant.
    private var paneAnimation: Animation? {
        QuietUI.reducesMotion(systemReduceMotion) ? nil : .easeInOut(duration: 0.3)
    }
    /// The selected session, resolved against the current listing so a session
    /// that has dropped out of it can't leave a dangling selection.
    private var selectedSession: SessionRecord? {
        guard let selectedSessionID else { return nil }
        return sessions.first { $0.id == selectedSessionID }
    }

    /// The patient as currently stored. `patient` is a snapshot handed in by the
    /// parent and can lag behind a save, so change-detection guards compare
    /// against this instead (falling back to the snapshot if it's not listed).
    private var storedPatient: Patient {
        appModel.patients.first { $0.id == patient.id } ?? patient
    }

    var body: some View {
        // The shared leading split, laid out from the window every time: a
        // system split view kept the list column at its first width and pushed
        // the session past the edge of a small window.
        let showsSession = PatientPageLayout.showsSessionPane(hasOpenSession: selectedSession != nil)
        LeadingPaneSplit(
            width: $listWidth,
            limit: { PatientPageLayout.listWidth(proposed: $0, total: $1) },
            dividerID: "patient-page-divider", dividerLabel: "Session list width",
            // With no session open there is nothing beside the list, so it takes the page.
            showsContent: showsSession
        ) {
            sessionListColumn
        } content: {
            sessionPane
        }
        // The pane, its line and its grip slide together; with Reduce Motion
        // the change is instant.
        .animation(paneAnimation, value: showsSession)
        .patientWindowTitle(storedPatient.name)
        .onAppear {
            appModel.access.viewedPatient(patient.id)
            refresh()
            openPendingSession()
            integrations.digestScheduler.patientOpened(patient)
        }
        .onChange(of: navigator.pendingSession) { _, _ in openPendingSession() }
        // A transcription finishing changes which sessions have a transcript or
        // recording, even when it isn't the session currently on screen.
        .onChange(of: transcription.outcomes) { _, _ in refresh() }
        .modifier(PatientPageUpdates(
            recording: recorder.active, openSessionID: selectedSessionID,
            onRecordingChanged: refresh, onOpenSessionChanged: noteOpenPage))
        .exportConfirmation($pendingExport, settings: settings)
        .dismissOnLock { pendingExport = nil }
        .alert(PsychotherapyExport.nothingToExportTitle, isPresented: $showNothingToExport) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(PsychotherapyExport.nothingToExportMessage)
        }
        .alert("Something went wrong", isPresented: errorBinding) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .confirmationDialog(promptedEdits.promptTitle, isPresented: $showUnsavedPrompt, titleVisibility: .visible) {
            Button("Save") {
                if editGuard.save() { applyPendingSelection() } else { pendingSelection = nil }
            }
            Button("Discard Edits", role: .destructive) {
                editGuard.discard()
                applyPendingSelection()
            }
            Button("Cancel", role: .cancel) { pendingSelection = nil }
        } message: {
            Text(promptedEdits.promptMessage)
        }
    }

    /// The patient's profile and session list, pinned to the top so a short
    /// column isn't centred in a tall window.
    private var sessionListColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 20)
                .frame(minHeight: 52)

            VStack(alignment: .leading, spacing: 22) {
                // Scrolls when the window is too short for it and the
                // session list, so the column never outgrows the window.
                ViewThatFits(in: .vertical) {
                    profileSection
                    ScrollView { profileSection }
                }
                // Outside the scroll, so the summary status and its
                // Pause/Resume stay in view in a short window.
                SummaryStatusRow(scheduler: integrations.digestScheduler, patientID: patient.id)

                Rectangle()
                    .fill(Theme.line.color)
                    .frame(height: 1)

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Sessions").eyebrowStyle()
                        Spacer()
                        Button {
                            newSession()
                        } label: {
                            Label("New session", systemImage: "plus")
                        }
                        .buttonStyle(.themed)
                    }

                    if !visibleDamagedSessions.isEmpty {
                        DamagedRecordsNotice(
                            title: visibleDamagedSessions.count == 1
                                ? "1 session couldn't be read"
                                : "\(visibleDamagedSessions.count) sessions couldn't be read",
                            entries: visibleDamagedSessions,
                            onDismiss: { entry in
                                settings.dismissDamagedRecord(id: entry.id)
                            }
                        )
                    }

                    sessionList
                }
                .frame(maxHeight: .infinity)
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 20)
        }
        .background(Theme.panel.color)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("patient-session-list-column")
    }

    /// The open session. Its pane is shown only while a session is open.
    private var sessionPane: some View {
        Group {
            if let selectedSession {
                let target = SessionTarget.request(sessionTarget, for: selectedSession.id)
                SessionDetailView(
                    patient: patient,
                    session: selectedSession,
                    chats: integrations.chats,
                    onSessionUpdated: refresh,
                    editGuard: editGuard,
                    initialTab: target?.initialTab ?? .transcript,
                    initialFocusedCommentID: target?.initialFocusedCommentID,
                    initialSearchFocus: target?.initialSearchFocus,
                    initialNoteFormat: target?.initialNoteFormat,
                    initialShowingMyNotes: target?.initialShowingMyNotes ?? false,
                    navigationToken: sessionNavigationToken,
                    onClose: { requestSelection(nil) }
                )
                .id(selectedSession.id)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.window.color)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("patient-session-pane")
    }

    /// A session to open, or `nil` to close the open one.
    private struct SessionSelection {
        let id: UUID?
    }

    /// The session list's selection, routed through `requestSelection` so a
    /// click on another session can't silently drop unsaved edits.
    /// A click on the list's empty space reports `nil`; that is ignored so it
    /// doesn't close the open session (it closes from the session's own Close
    /// button, or when the session itself disappears, see `refresh`).
    private var guardedSelection: Binding<UUID?> {
        Binding(
            get: { selectedSessionID },
            set: { newValue in
                // The open session reported back is not a new pick: it keeps its target.
                guard let newValue, newValue != selectedSessionID else { return }
                sessionTarget = nil
                requestSelection(newValue)
            }
        )
    }

    private func requestSelection(_ id: UUID?) {
        guard id != selectedSessionID else { return }
        if editGuard.hasUnsavedEdits {
            pendingSelection = SessionSelection(id: id)
            promptedEdits = editGuard.unsavedEdits
            showUnsavedPrompt = true
        } else {
            selectedSessionID = id
        }
    }

    private func applyPendingSelection() {
        if let pendingSelection { selectedSessionID = pendingSelection.id }
        pendingSelection = nil
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
    }

    private var showsMedications: Bool {
        appModel.featureRegistry.contains(id: PatientMedicationsFeatureModule.id)
    }

    private var askAllButton: some View {
        Button {
            openWindow(id: PatientChatWindow.windowID, value: patient.id)
        } label: {
            Label("Ask about this patient", systemImage: "bubble.left.and.bubble.right")
        }
        .buttonStyle(.themed)
        .disabled(sessions.isEmpty)
    }

    private var exportButton: some View {
        Button {
            exportRecords()
        } label: {
            Label("Export all records", systemImage: "square.and.arrow.up.on.square")
        }
        .buttonStyle(.themed)
        .disabled(sessions.isEmpty || exports.isRunning)
        .help(exports.isRunning
            ? "An export is already running"
            : "Save every transcript and progress note as a zip of text files. Clinical history, medications, AI conversations, private comments and psychotherapy notes are not included. It's prepared in the background and you'll be told when it's ready.")
    }

    private var psychotherapyExportButton: some View {
        Button {
            guard let store = appModel.store, !exports.isRunning else { return }
            do {
                guard try PsychotherapyExport.hasAnythingToExport(store: store, sessions: sessions) else {
                    showNothingToExport = true
                    return
                }
            } catch {
                errorMessage = error.localizedDescription
                return
            }
            pendingExport = ExportConfirmation(
                patientName: patient.name, noun: "session", count: sessions.count, fileType: "zip",
                scope: .psychotherapy
            ) { exportPsychotherapyNotes() }
        } label: {
            Label("Export psychotherapy notes…", systemImage: "lock.doc")
        }
        .buttonStyle(.themed)
        .disabled(sessions.isEmpty || exports.isRunning)
        .help("Save your psychotherapy notes and private comments on their own, apart from the clinical record. You'll confirm you have authorization first.")
    }

    /// The profile and the patient-wide actions.
    private var profileSection: some View {
        VStack(alignment: .leading, spacing: 22) {
            PatientProfileCard(
                patient: storedPatient,
                showsMedications: showsMedications,
                onEdit: onEditProfile
            )

            // Side by side when they fit, stacked when the column is narrow.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    askAllButton
                    exportButton
                    psychotherapyExportButton
                }
                VStack(alignment: .leading, spacing: 8) {
                    askAllButton
                    exportButton
                    psychotherapyExportButton
                }
            }
        }
    }

    /// The session list. Selection is by id and goes through `guardedSelection`,
    /// so the unsaved-edits prompt still guards every switch.
    private var sessionList: some View {
        List(sessions, selection: guardedSelection) { session in
            SessionRow(
                session: session,
                isSelected: session.id == selectedSessionID,
                isTranscribing: transcription.job(for: session.id) != nil,
                isQueued: transcription.isWaiting(session.id),
                isRecording: isRecording(session)
            )
            .tag(session.id)
            .accessibilityIdentifier("session-row")
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        // Never let the list collapse to a sliver when the editors above
        // it claim the space; it takes whatever is left, at least 120pt.
        .frame(minHeight: 120, maxHeight: .infinity)
        // Rows carry their own 8pt inset, so the list reaches 8pt past the
        // column's gutter and the selected fill lines up with the fields above.
        .padding(.horizontal, -8)
        .overlay {
            if SessionListEmptyState.isShown(sessionCount: sessions.count, listingFailed: listingFailed) {
                ContentUnavailableView {
                    Label(SessionListEmptyState.title, systemImage: "waveform")
                } description: {
                    Text(SessionListEmptyState.detail)
                } actions: {
                    Button(SessionListEmptyState.newSessionButton) { newSession() }
                        .buttonStyle(.themePrimary)
                }
            }
        }
    }

    /// Whether the app-wide recorder is recording into this session's folder.
    private func isRecording(_ session: SessionRecord) -> Bool {
        recorder.isRecording
            && recorder.active?.patientSlug == patient.slug
            && recorder.active?.sessionFolder == session.folderName
    }

    /// The patient's name (click or the pencil to rename) with a count of their
    /// sessions.
    private var header: some View {
        HStack(spacing: 6) {
            Text(storedPatient.name)
                .font(Theme.Typography.title)
                .foregroundStyle(Theme.text.color)
                .lineLimit(2)
                .onTapGesture { onEditProfile(.name) }
            Button { onEditProfile(.name) } label: {
                Label("Edit Profile", systemImage: "pencil")
            }
            .buttonStyle(.themeIcon)
            .controlSize(.small)
            .help("Edit name and profile")
            Spacer(minLength: 8)
            Chip(sessionSummary)
        }
    }

    private var sessionSummary: String {
        PatientSessionText.summary(count: sessions.count)
    }

    /// Remembers which session is open, for coming back after a lock. Not while
    /// the folder is locked, when the list only looks empty.
    private func noteOpenPage() {
        guard !appModel.isEncryptionEnabled || appModel.isEncryptionUnlocked else { return }
        navigator.openPage = AppNavigator.OpenPage(patientID: patient.id, sessionID: selectedSessionID)
    }

    private func refresh() {
        guard let store = appModel.store else { return }
        do {
            let listing = try store.sessionListing(for: patient)
            sessions = listing.sessions
            damagedSessions = listing.unreadable
            listingFailed = false
            // Drop a selection whose session is no longer listed.
            if let id = selectedSessionID, !listing.sessions.contains(where: { $0.id == id }) {
                selectedSessionID = nil
            }
        } catch {
            listingFailed = true
            errorMessage = error.localizedDescription
        }
    }

    /// Selects the session global search or Spotlight asked for, if it belongs
    /// to this patient. Goes through `requestSelection`, so unsaved edits
    /// are still guarded.
    private func openPendingSession() {
        guard let pending = navigator.pendingSession, pending.patientID == patient.id else { return }
        navigator.pendingSession = nil
        // One started from the menu bar may not be in the list yet.
        if pending.target(in: sessions) == nil { refresh() }
        guard let session = pending.target(in: sessions) else { return }
        sessionTarget = SessionTarget(sessionID: session.id, request: pending)
        // The open session moves to the target; any other reads it as it opens,
        // so the one on screen stays put behind the unsaved-edits prompt.
        if selectedSessionID == session.id {
            sessionNavigationToken += 1
        } else {
            requestSelection(session.id)
        }
    }

    private func newSession() {
        do {
            guard let session = try appModel.pressNewSession(for: patient) else { return }
            refresh()
            requestSelection(session.id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Asks where to save, then builds the zip in the background. A whole patient's
    /// history is far too long for one PDF, so this is text files in a zip; PDF, Word
    /// and Markdown are per session and per note.
    /// Writes the psychotherapy notes and private comments as their own zip,
    /// after the authorization confirmation. Never part of "Export all records".
    private func exportPsychotherapyNotes() {
        guard let store = appModel.store, !exports.isRunning else { return }
        guard let destination = FileSaver.chooseDestination(
            suggestedName: FileSaver.exportFileName(forPatientNamed: patient.name, "Psychotherapy notes") + ".zip",
            type: .zip
        ) else { return }
        let patient = patient
        let sessions = sessions
        let model = appModel
        let detail = AuditDetail.exportedPsychotherapyNotes
        exports.start(destination: destination, onFinished: { _ in
            model.recordAudit(.recordExported, subjectID: patient.id.uuidString, detail: detail)
        }, onFailed: {
            model.recordAudit(.exportFailed, subjectID: patient.id.uuidString, detail: detail)
        }) { progress, isCancelled in
            try PsychotherapyExport.write(
                patientName: patient.name,
                sessionCount: sessions.count,
                loadEntry: { try PsychotherapyExport.load(store: store, session: sessions[$0]) },
                to: destination,
                authorized: true,
                progress: progress,
                isCancelled: isCancelled
            )
        }
    }

    private func exportRecords() {
        guard appModel.store != nil, !exports.isRunning else { return }
        if let refusal = editGuard.unsavedEdits.exportRefusal {
            errorMessage = refusal
            return
        }
        pendingExport = ExportConfirmation(
            patientName: patient.name, noun: "session", count: sessions.count, fileType: "zip", scope: .patientWide
        ) { saveRecords() }
    }

    private func saveRecords() {
        guard let store = appModel.store, !exports.isRunning else { return }
        guard let destination = FileSaver.chooseDestination(
            suggestedName: FileSaver.exportFileName(forPatientNamed: patient.name, "Records") + ".zip",
            type: .zip
        ) else { return }
        let patient = patient
        let sessions = sessions
        let unreadableSessions = damagedSessions.count
        let model = appModel
        exports.start(
            patientName: patient.name,
            background: patient.notes,
            sessionCount: sessions.count,
            unreadableSessions: unreadableSessions,
            load: { try ArchiveLoader.load(store: store, patient: patient, session: sessions[$0]) },
            destination: destination
        ) { outcome in
            model.recordAudit(
                .recordExported, subjectID: patient.id.uuidString,
                detail: .exportedPatientRecords(sessions: outcome.sessionCount)
            )
        } onFailed: {
            model.recordAudit(.exportFailed, subjectID: patient.id.uuidString, detail: "Patient records, zip")
        }
    }
}

/// Changes from outside the patient page that it follows: a recording starting
/// or ending (it may be in a session made from the menu bar), and which of its
/// sessions is open.
private struct PatientPageUpdates: ViewModifier {
    let recording: SessionRecorder.ActiveRecording?
    let openSessionID: UUID?
    let onRecordingChanged: () -> Void
    let onOpenSessionChanged: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: recording) { _, _ in onRecordingChanged() }
            .onChange(of: openSessionID, initial: true) { _, _ in onOpenSessionChanged() }
    }
}

private struct SessionRow: View {
    let session: SessionRecord
    var isSelected = false
    var isTranscribing = false
    var isQueued = false
    var isRecording = false

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        return f
    }()

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        return f
    }()

    private var detail: String {
        if isRecording { return "Recording in progress" }
        if isTranscribing { return "Transcribing…" }
        if isQueued { return "Waiting to transcribe" }
        var parts = [Self.timeFormatter.string(from: session.date)]
        if session.hasRecording { parts.append("Audio") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.dateFormatter.string(from: session.date))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.text.color)
                    .lineLimit(1)
                Text(detail)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(Theme.muted.color)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if isTranscribing {
                ProgressView()
                    .controlSize(.small)
                    .help("Transcribing…")
            }
            HStack(spacing: 4) {
                if isRecording { Chip("Recording", tone: .recording, showsDot: true) }
                if session.hasTranscript { Chip("Transcript") }
                if session.hasSummary { Chip("Note") }
            }
        }
        .accessibilityElement(children: .combine)
        .themeListRow(isSelected: isSelected, surface: Theme.panel)
    }
}
