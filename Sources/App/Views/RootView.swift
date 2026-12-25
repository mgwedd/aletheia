import SwiftUI

/// Shows and hides the patients sidebar: the title-bar button and View > Show/Hide
/// Sidebar (⌃⌘S). Dragging its edge far enough left hides it, and dragging
/// from the window's left edge brings it back.
enum SidebarToggle {
    static func title(shown: Bool) -> String { shown ? "Hide Sidebar" : "Show Sidebar" }

    @MainActor static func toggle(_ settings: AppSettings) {
        withAnimation(QuietUI.motion(.easeInOut(duration: 0.2))) { settings.sidebarShown.toggle() }
    }
}

struct RootView: View {
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var integrations: Integrations
    @EnvironmentObject private var updateService: UpdateService
    @EnvironmentObject private var encryption: EncryptionManager
    @EnvironmentObject private var recorder: SessionRecorder
    @EnvironmentObject private var transcription: TranscriptionCoordinator
    @EnvironmentObject private var exports: ExportJobCenter
    @EnvironmentObject private var license: LicenseState
    @ObservedObject private var navigator = AppNavigator.shared
    @ObservedObject private var setAside = SetAsideRecordings.shared
    @Environment(\.openWindow) private var openWindow
    @State private var selectedPatient: Patient?
    /// Where to come back to once the encrypted folder is unlocked again.
    @State private var heldPage: AppNavigator.OpenPage?
    @State private var showSettings = false
    /// The full update prompt, opened from the update banner's "What's New…".
    @State private var showUpdateDetails = false
    /// The license strip's text when the therapist closed it; it returns once the text changes.
    @State private var dismissedLicenseText: String?
    /// The search field at the foot of the sidebar and its results (see `GlobalSearchField`).
    @StateObject private var search = GlobalSearchModel()
    @FocusState private var searchFocused: Bool
    /// The search home's large field, which ⌘F focuses while no patient is open.
    @FocusState private var homeSearchFocused: Bool
    /// The patient whose profile is being edited; the sheet is shared by the
    /// detail view's Edit button and the sidebar's context menu.
    @State private var editingProfile: Patient?
    @State private var editingFocus: ProfileField = .name
    /// Unsaved edits from a profile editor that closed because the app locked.
    /// The next editor opened for the same patient starts from them.
    @State private var lockedProfileDraft: Patient?

    var body: some View {
        LeadingPaneSplit(
            width: $settings.sidebarWidth,
            isShown: $settings.sidebarShown,
            limit: { SidebarLayout.width(proposed: $0, total: $1) },
            collapseWidth: SidebarLayout.collapseWidth,
            dividerID: "sidebar-divider",
            dividerLabel: "Sidebar width",
            revealID: "sidebar-reveal-edge",
            revealLabel: "Drag to show the sidebar"
        ) {
            PatientsListView(
                selectedPatient: $selectedPatient,
                search: search,
                searchFocused: $searchFocused,
                onOpenSearchResult: { openSearchResult($0) },
                onOpenSettings: { showSettings = true },
                onEditProfile: { editingFocus = .name; editingProfile = $0 }
            )
        } content: {
            // Results cover the detail pane while there is a query, and the pane
            // stays underneath (so an open session keeps its unsaved edits).
            detailContent
                .accessibilityHidden(search.hasQuery && hasOpenPatient)
                .overlay {
                    // With no patient open the search home shows its own results.
                    if search.hasQuery && hasOpenPatient {
                        GlobalSearchResultsView(model: search, onOpen: { openSearchResult($0) })
                    }
                }
                // Data-safety notices: an unopenable database (nothing can be saved),
                // a failed save, license and other strips. Non-blocking, and pinned
                // to the top of this pane. Set on the column: set on the split view,
                // the strips covered the top of the pane, hiding the search field
                // once a query moved it there.
                .safeAreaInset(edge: .top, spacing: 0) { dataSafetyNotices }
        }
        .toolbar {
            // The one toolbar item, so nothing can push it into the » overflow
            // and leave a hidden sidebar with no way back.
            ToolbarItem(placement: .navigation) {
                Button { SidebarToggle.toggle(settings) } label: {
                    Label(SidebarToggle.title(shown: settings.sidebarShown), systemImage: "sidebar.leading")
                }
                .help(SidebarToggle.title(shown: settings.sidebarShown))
                .accessibilityIdentifier("sidebar-toggle")
            }
        }
        .modifier(GlobalSearchRunning(
            search: search, appModel: appModel, isFocused: hasOpenPatient ? $searchFocused : $homeSearchFocused))
        // A records export keeps running while the therapist works; its progress and
        // the finished file are shown here whichever patient is open.
        .overlay(alignment: .bottomTrailing) {
            VStack(alignment: .trailing, spacing: 8) {
                // A finished note is announced here too, so it is seen from any screen.
                NoteReadyToast(center: integrations.noteReady)
                ExportStatusToast(center: exports)
            }
            .padding(16)
        }
        #if DEBUG
        .overlay(alignment: .topLeading) { if FixtureMode.isActive { FixtureProbeOverlay() } }
        #endif
        .dismissOnLock { showSettings = false }
        .sheet(isPresented: $showSettings) {
            SettingsView()
                .environmentObject(settings)
                .environmentObject(appModel)
                .environmentObject(integrations)
                .environmentObject(updateService)
                .environmentObject(encryption)
                .environmentObject(license)
                .environmentObject(exports)
                // The window's own cover is behind this sheet.
                .overlay {
                    if encryption.isConverting { EncryptionConversionView().environmentObject(encryption) }
                }
        }
        .sheet(item: $editingProfile) { patient in
            PatientProfileEditor(
                patient: appModel.patients.first { $0.id == patient.id } ?? patient,
                showsMedications: appModel.featureRegistry.contains(id: PatientMedicationsFeatureModule.id),
                initialFocus: editingFocus,
                draft: lockedProfileDraft?.id == patient.id ? lockedProfileDraft : nil,
                onLockDraft: { lockedProfileDraft = $0 }
            )
            .environmentObject(appModel)
        }
        .sheet(isPresented: updatePresented) {
            if let release = updateService.available {
                UpdatePromptView(
                    release: release,
                    onUpdate: { updateService.installAvailableUpdate() },
                    onSkip: { updateService.skipAvailableVersion() },
                    onLater: { updateService.dismiss() }
                )
            }
        }
        .alert("Something went wrong", isPresented: errorBinding) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(appModel.errorMessage ?? "")
        }
        .alert(appModel.fileVaultNotice?.title ?? "", isPresented: fileVaultBinding) {
            Button("Open System Settings") { SystemSettingsLinks.openFileVaultSettings() }
            Button(appModel.fileVaultNotice == .blocked ? "Cancel" : "Continue", role: .cancel) {}
        } message: {
            Text(appModel.fileVaultNotice?.message ?? "")
        }
        .alert("Update Aletheia", isPresented: schemaWarningBinding) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(appModel.schemaWarning ?? "")
        }
        // Here rather than on the session screen, so it appears whatever is on
        // screen and names the session that is actually recording.
        .alert(RecordingLimit.Alert.title, isPresented: $recorder.longRunningReminder) {
            Button(RecordingLimit.Alert.keep, role: .cancel) {}
            Button(RecordingLimit.Alert.stop, role: .destructive) { Task { await recorder.stop() } }
        } message: {
            Text(SessionNotifications.longRecordingReminder(
                patientName: recorder.active?.patientName ?? "This patient",
                policy: .init(showFullName: true, isLocked: false)   // in-app alert behind the app lock, not a lock-screen banner
            ).body)
        }
        // `selectedPatient` is a snapshot; keep it in step with saves (matched by
        // id) so the detail view and sidebar selection never hold a stale copy.
        // The detail view's identity is keyed on the id and folder, so this refresh
        // doesn't recreate it or drop in-progress edits.
        .onChange(of: appModel.patients) { _, patients in updateSelection(from: patients) }
        .onChange(of: navigator.pendingPatientID) { _, _ in navigateToPendingPatient() }
        .onAppear { navigateToPendingPatient() }
        .onChange(of: navigator.offeredLicenseKey) { _, _ in showOfferedLicenseKey() }
        .onAppear { showOfferedLicenseKey() }
        .modifier(SearchActivityReporting(
            appModel: appModel, recorder: recorder, transcription: transcription, inferenceQueue: integrations.inferenceQueue))
    }

    @ViewBuilder
    private var detailContent: some View {
        if let selectedPatient, appModel.patients.contains(where: { $0.id == selectedPatient.id }) {
            PatientDetailView(patient: selectedPatient, onEditProfile: { field in editingFocus = field; editingProfile = selectedPatient })
                .id(PageIdentity(patientID: selectedPatient.id, dataFolder: appModel.lastDataRootPath))
                .background(Theme.window.color)
        } else {
            SearchHomeView(
                model: search, onOpen: { openSearchResult($0) }, isFocused: $homeSearchFocused
            )
            // So no patient's name is left in the title bar.
            .navigationTitle(LockCoverPolicy.appTitle)
        }
    }

    /// What makes a patient page the same page. The folder is part of it: a copy
    /// of the data folder holds the same patients, and a page left up from the
    /// folder before would show, and save, that folder's content.
    private struct PageIdentity: Hashable {
        let patientID: UUID
        let dataFolder: String?
    }

    private func updateSelection(from patients: [Patient]) {
        let next = PatientSelection.next(
            current: selectedPatient?.id, openPage: navigator.openPage, heldPage: heldPage,
            patientIDs: patients.map(\.id),
            folderLocked: encryption.state.isFolderClosed)
        heldPage = next.heldPage
        let patient = patients.first { $0.id == next.patientID }
        if patient != selectedPatient { selectedPatient = patient }
        // A session asked for since the lock wins over the one that was open.
        if let patient, let sessionID = next.sessionID, navigator.pendingSession == nil {
            navigator.requestOpenSession(patientID: patient.id, sessionID: sessionID)
        }
    }

    private var hasOpenPatient: Bool {
        if let selectedPatient { return appModel.patients.contains { $0.id == selectedPatient.id } }
        return false
    }

    /// Opens a search result: selects the patient and, for anything inside a
    /// session, opens that session where the match is. Then the search clears.
    private func openSearchResult(_ hit: SearchHit) {
        let destination = SearchHitDestination(hit)
        selectedPatient = hit.patient
        if let sessionID = destination.sessionID {
            navigator.requestOpenSession(
                patientID: destination.patientID,
                sessionID: sessionID,
                initialTab: destination.tab,
                initialNoteFormat: destination.noteFormat,
                initialShowingMyNotes: destination.showingMyNotes,
                initialFocusedCommentID: destination.commentID,
                initialSearchFocus: destination.searchFocus(query: search.query)
            )
        }
        search.clear()
        searchFocused = false
    }

    private var doctorAvailable: Bool {
        appModel.featureRegistry.contains(id: DoctorFeatureModule.id)
    }

    @ViewBuilder
    private var dataSafetyNotices: some View {
        VStack(spacing: 0) {
            if let failure = appModel.databaseState.failure {
                DatabaseUnavailableBanner(
                    failure: failure,
                    dataFolder: settings.dataRootURL,
                    showDoctorButton: doctorAvailable,
                    onOpenDoctor: { openWindow(id: DoctorFeatureModule.windowID) },
                    onTryAgain: { appModel.reopenDatabase() },
                    onChooseFolder: { appModel.chooseDataFolder() }
                )
            } else if let subject = appModel.saveFailureSubject {
                // Only when the database itself is open: an unopenable database is
                // already covered by the banner above.
                SaveFailureStrip(
                    subject: subject,
                    showDoctorButton: doctorAvailable,
                    onOpenDoctor: { openWindow(id: DoctorFeatureModule.windowID) },
                    onDismiss: { appModel.dismissSaveFailure() }
                )
            }
            if appModel.auditWriteFailed {
                SecurityAlertStrip(message: SecurityPosture.auditWriteFailedDetail)
            }
            ForEach(appModel.securityAlerts) { alert in
                SecurityAlertStrip(message: alert.message) { appModel.dismissSecurityAlert(alert) }
            }
            if LicenseBanner.text(for: license.status) != dismissedLicenseText {
                LicenseBanner(
                    status: license.status,
                    onOpenSettings: {
                        navigator.requestSettings(.license)
                        showSettings = true
                    },
                    onExportRecords: {
                        navigator.requestSettings(.exportAllRecords)
                        showSettings = true
                    },
                    onDismiss: { dismissedLicenseText = LicenseBanner.text(for: license.status) }
                )
            }
            if let release = updateService.available {
                UpdateBanner(
                    release: release,
                    onDetails: { showUpdateDetails = true },
                    onUpdate: { updateService.installAvailableUpdate() },
                    onLater: { updateService.dismiss() }
                )
            }
            if !setAside.items.isEmpty {
                SetAsideRecordingsStrip(count: setAside.items.count) {
                    navigator.requestSettings(.setAsideRecordings)
                    showSettings = true
                }
            }
        }
    }

    /// A key from a license link: Settings > License key shows it. During first run
    /// the license step does instead.
    private func showOfferedLicenseKey() {
        guard navigator.offeredLicenseKey != nil, settings.hasCompletedFirstRun else { return }
        navigator.requestSettings(.license)
        showSettings = true
    }

    /// Honors a navigation request from outside this window's own controls: a
    /// note-ready notice, the menu bar, Spotlight or an App Intent.
    private func navigateToPendingPatient() {
        guard let id = navigator.pendingPatientID else { return }
        appModel.refreshPatients()
        if let match = appModel.patients.first(where: { $0.id == id }) {
            selectedPatient = match
            // Results would stay over the page that was asked for.
            search.clear()
            searchFocused = false
        }
        navigator.pendingPatientID = nil
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { appModel.errorMessage != nil },
            set: { if !$0 { appModel.errorMessage = nil } }
        )
    }

    /// Closing the prompt keeps the banner; its buttons clear `available`, which closes both.
    private var updatePresented: Binding<Bool> {
        Binding(
            get: { showUpdateDetails && updateService.available != nil },
            set: { showUpdateDetails = $0 }
        )
    }

    private var fileVaultBinding: Binding<Bool> {
        Binding(
            get: { appModel.fileVaultNotice != nil },
            set: { if !$0 { appModel.fileVaultNotice = nil } }
        )
    }

    private var schemaWarningBinding: Binding<Bool> {
        Binding(
            get: { appModel.schemaWarning != nil },
            set: { if !$0 { appModel.schemaWarning = nil } }
        )
    }
}

/// Tells the background search-index sweep when to wait: while recording,
/// transcribing, or while the AI model is generating.
private struct SearchActivityReporting: ViewModifier {
    let appModel: AppModel
    @ObservedObject var recorder: SessionRecorder
    @ObservedObject var transcription: TranscriptionCoordinator
    @ObservedObject var inferenceQueue: InferenceQueue

    func body(content: Content) -> some View {
        content
            .onChange(of: recorder.isRecording, initial: true) { _, on in
                appModel.searchActivity.set(.recording, active: on)
            }
            .onChange(of: transcription.isBusy, initial: true) { _, on in
                appModel.searchActivity.set(.transcription, active: on)
            }
            .onChange(of: inferenceQueue.running != nil, initial: true) { _, on in
                appModel.searchActivity.set(.model, active: on)
            }
    }
}

/// Runs the global search whenever its query or its limits change (each run
/// cancels the one before), keeps it current as the index changes, and binds
/// ⌘F for the window.
private struct GlobalSearchRunning: ViewModifier {
    @ObservedObject var search: GlobalSearchModel
    let appModel: AppModel
    var isFocused: FocusState<Bool>.Binding

    private struct Run: Equatable {
        let query: String
        let limits: GlobalSearchLimits
    }

    func body(content: Content) -> some View {
        content
            .background { GlobalSearchHotkey(isFocused: isFocused) }
            .task(id: Run(query: search.query, limits: search.limits)) {
                await search.runAndRefresh(
                    store: { appModel.store }, revision: { appModel.searchIndexMonitor.revision })
            }
    }
}
