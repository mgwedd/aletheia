import SwiftUI
import AppKit
import Combine
#if canImport(CoreSpotlight)
import CoreSpotlight
#endif

private extension View {
    /// Applies `SpotlightContinuationModifier` only when the build ships the
    /// Spotlight feature module — a build without it must not route a stray
    /// Spotlight continuation into the app.
    @ViewBuilder
    func spotlightContinuation(enabled: Bool) -> some View {
        if enabled {
            modifier(SpotlightContinuationModifier())
        } else {
            self
        }
    }
}

/// Launch-time setup that has to happen before the first window exists.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        // A test run launches this app as its host: keep it from taking focus.
        if let policy = TestHost.activationPolicy() { NSApp.setActivationPolicy(policy) }
        // Before any window is created, so a forced Light or Dark appearance
        // never flashes the system one first.
        AppSettings.shared.appearance.apply()
        HelpTipsStore.configure()
        LeftoverDownloads.sweepAtLaunch()
        // `aletheia://` links (the key page's "Open in Aletheia"). Handled here, not
        // by SwiftUI, so a link never opens a second main window.
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleGetURL(_:withReply:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    @MainActor @objc func handleGetURL(_ event: NSAppleEventDescriptor, withReply reply: NSAppleEventDescriptor) {
        guard let text = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URL(string: text),
              AppNavigator.shared.offerLicenseKey(from: url)
        else { return }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Quitting (⌘Q, the menu-bar Quit, logout or restart) waits for the
    /// running work to wind down, but never longer than the shutdown deadline,
    /// and never with an alert: interrupted work is saved for the next launch.
    @MainActor func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let shutdown = AppLifecycle.shutdown else { return .terminateNow }
        // Already winding down: the reply below ends this quit too.
        guard !shutdown.isShuttingDown else { return .terminateLater }
        Task { @MainActor in
            await shutdown.shutDown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    @MainActor func applicationDidFinishLaunching(_ notification: Notification) {
        TestHost.concealWindowsWhenHostingTests()
        QuitSignals.install()
        #if DEBUG
        HarnessRun.runIfRequested()
        #endif
    }
}

@main
struct AletheiaApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var settings = AppSettings.shared
    @StateObject private var appModel: AppModel
    @StateObject private var integrations: Integrations
    @StateObject private var updateService: UpdateService
    @StateObject private var appLock: AppLock
    /// Tier-2 at-rest encryption: owns the folder's key lifecycle and hands the
    /// stores a `FileProtector`. Off until the user turns it on in Settings.
    @StateObject private var encryption: EncryptionManager
    /// One recorder for the whole app, shared by the session view and the
    /// menu-bar control so both drive (and reflect) the same recording.
    @StateObject private var recorder: SessionRecorder
    /// App-level transcription runner, so progress survives leaving the session
    /// screen and shows in the sidebar and menu bar.
    @StateObject private var transcription: TranscriptionCoordinator
    /// Patient-records exports run in the background and report through this.
    @StateObject private var exports: ExportJobCenter
    /// The offline license check. Gates only new recording and AI.
    @StateObject private var license: LicenseState
    /// Fetches the signed revocation list once a day while update checks are on.
    private let revocations: RevocationRefresher
    /// Keeps every app window out of screen sharing per the setting, and hides
    /// sheets, alerts and popovers while the app is locked.
    private let windowShield: WindowShield
    /// Frees the built-in model's memory once the app has sat idle.
    private let modelUnloader: ModelIdleUnloader
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openWindow) private var openWindow
    @State private var showDataFolderMove = false

    init() {
        let settings = AppSettings.shared
        _settings = StateObject(wrappedValue: settings)
        #if DEBUG
        let encryption = FixtureMode.isActive
            ? EncryptionManager(dataRootProvider: { settings.dataRootURL },
                                deviceKeys: FixtureMode.deviceKeys, defaults: FixtureMode.defaults,
                                autoUnlockAtLaunch: false)
            : EncryptionManager(dataRootProvider: { settings.dataRootURL }, autoUnlockAtLaunch: false)
        #else
        let encryption = EncryptionManager(dataRootProvider: { settings.dataRootURL }, autoUnlockAtLaunch: false)
        #endif
        encryption.isAnotherCopyRunning = { LeftoverDownloads.anotherCopyIsRunning }
        _encryption = StateObject(wrappedValue: encryption)
        let appLock = AppLock(
            settings: settings,
            lockRequired: { [weak encryption] in encryption?.requiresAppLock ?? false },
            lockRequirementChanges: encryption.objectWillChange.eraseToAnyPublisher())
        // The key comes off the keychain only when the app is not locked at launch.
        if !appLock.isLocked { encryption.autoUnlockFromDevice() }
        SessionSearch.setAppLocked(appLock.isLocked)   // before AppModel builds the index: it starts closed behind the lock
        #if DEBUG
        let appModel = FixtureMode.isActive
            ? AppModel(settings: settings, encryption: encryption, spotlightIndexer: FixtureSpotlight(),
                       featureRegistry: .compose(tier: FixtureMode.scenario?.buildTier ?? .dev, from: FeatureRegistry.allModules))
            : AppModel(settings: settings, encryption: encryption)
        if FixtureMode.isActive {
            appModel.diskProbe = FixtureMode.disk
            FixtureMode.seed(appModel)
            FixtureMode.openRequestedSession(appModel)
        }
        #else
        let appModel = AppModel(settings: settings, encryption: encryption)
        #endif
        _appModel = StateObject(wrappedValue: appModel)
        settings.onAuditedChange = { [weak appModel] detail in
            appModel?.recordAudit(.securitySettingChanged, detail: detail)
        }
        #if DEBUG
        let integrations = Integrations(
            settings: settings, transcriber: FixtureMode.transcriber,
            notifier: FixtureMode.isActive ? FixtureMode.notifier : nil)
        #else
        let integrations = Integrations(settings: settings)
        #endif
        _integrations = StateObject(wrappedValue: integrations)
        appModel.folderWillClose = { [weak integrations] in integrations?.chats.closeAll() }
        integrations.noteReady.watchPatients(of: appModel)
        let license = LicenseState(settings: settings)
        _license = StateObject(wrappedValue: license)
        revocations = RevocationRefresher(settings: settings, license: license)
        integrations.inferenceQueue.licenseRefusal = { [weak license] in license?.newWorkRefusal }
        integrations.inferenceQueue.onJobStarted = { [weak appModel] kind in appModel?.access.aiUsed(kind) }
        PHIPasteboard.onCopy = { [weak appModel] kind in appModel?.recordAudit(.phiCopied, detail: kind) }
        let transcription = TranscriptionCoordinator(
            appModel: appModel,
            integrations: integrations,
            settings: settings
        )
        _transcription = StateObject(wrappedValue: transcription)
        let recorder = SessionRecorder()
        recorder.licenseRefusal = { [weak license] in license?.newWorkRefusal }
        recorder.folderRefusal = { [weak encryption] in encryption?.conversionRefusal }
        appModel.newRecordingRefusal = { [weak recorder] in recorder?.newRecordingRefusal }
        appModel.patientDeletionRefusal = { [weak recorder, weak transcription, weak encryption] patient, sessions in
            encryption?.conversionRefusal
                ?? PatientDeletionPolicy.refusal(for: patient, sessions: sessions, recorder: recorder, transcription: transcription)
        }
        appModel.importsAudio = { [weak license] in
            #if DEBUG
            if FixtureMode.scenario?.testLicense == true { return true }
            #endif
            return license?.isTestLicense ?? false
        }
        transcription.recordingSessionID = { [weak recorder] in recorder?.stagingSessionID }
        recorder.onStopped = { [weak transcription, weak integrations] in
            integrations?.digestScheduler.recordingStopped()
            transcription?.startAfterRecording($0)
        }
        // VoiceOver says how the recording and transcription get on: the menu bar
        // can run them with no window open, so it isn't left to a screen.
        recorder.onMoment = { SpokenNotice.post($0.spoken) }
        transcription.onEnded = { if let words = $0.spoken { SpokenNotice.post(words) } }
        recorder.onNotice = { [weak appModel] in appModel?.noteRecordingProblem($0) }
        recorder.callAudioAbsence = CallAudioAbsence(defaults: UserDefaults.standard)
        recorder.onNoticeCleared = { [weak appModel] in appModel?.dismissSecurityAlert($0) }
        recorder.onUrgentNotice = { [weak integrations] alert in
            guard let content = SessionNotifications.recordingProblem(alert) else { return }
            Task { await integrations?.makeNotifier().post(content) }
        }
        // Also a system notification, so it's noticed when the app isn't
        // focused (the therapist has likely switched to the call window).
        recorder.onLongRunning = { [weak integrations] recording in
            Task {
                await integrations?.makeNotifier().post(
                    SessionNotifications.longRecordingReminder(
                        patientName: recording.patientName,
                        policy: .current(showFullName: settings.notificationsShowPatientNames)
                    )
                )
            }
        }
        _recorder = StateObject(wrappedValue: recorder)
        let exports = ExportJobCenter(notifier: UserNotificationService())
        _exports = StateObject(wrappedValue: exports)
        ReturnKeyActivation.install()
        AppLifecycle.configure(
            settings: settings, appModel: appModel, recorder: recorder,
            transcription: transcription, integrations: integrations, exports: exports)
        _updateService = StateObject(wrappedValue: UpdateService(
            checker: AppcastUpdateChecker(),
            currentVersion: UpdateService.bundleVersion()
        ))
        // Record each successful unlock in the on-device audit log (HIPAA
        // §164.312(b)). AppLock stays decoupled from the log via this hook.
        appLock.onUnlock = { [weak appModel, weak encryption] in
            encryption?.autoUnlockFromDevice()
            appModel?.recordAudit(.appUnlocked)
            appModel?.noteUnlockSuccess()
            appModel?.reindexSpotlight()
        }
        appLock.onLock = { [weak encryption] in encryption?.lock() }
        // A recording or transcription keeps the key it started with until it
        // ends; dropping it mid-way would leave the audio unsealed. A conversion of
        // the folder holds its own, and the folder locks once it is over.
        appLock.observeBackgroundWork(
            busy: { [weak recorder, weak transcription, weak encryption] in
                (recorder.map { $0.isBusy || $0.hasOpenRecording } ?? false) || (transcription?.isBusy ?? false)
                    || (encryption?.isConverting ?? false)
            },
            changes: recorder.objectWillChange
                .merge(with: transcription.objectWillChange, encryption.objectWillChange).eraseToAnyPublisher()
        )
        encryption.isWritingInBackground = { [weak recorder, weak transcription, weak appModel, weak exports] in
            (recorder.map { $0.isBusy || $0.hasOpenRecording } ?? false) || (transcription?.isBusy ?? false)
                || (exports?.isRunning ?? false) || (appModel?.isBackingUp ?? false)
        }
        settings.dataFolderChangeRefusal = { [weak recorder, weak transcription, weak encryption] in
            encryption?.conversionRefusal ?? DataFolderChange.refusal(
                recording: recorder.map { $0.isBusy || $0.hasOpenRecording } ?? false,
                transcribing: transcription?.isBusy ?? false)
        }
        // A recording, transcription or AI job means the model is about to be
        // needed (the note follows the recording), so each holds it loaded.
        let modelUnloader = ModelIdleUnloader(settings: settings, isBusy: {
            [weak recorder, weak transcription, weak integrations] in
            (recorder.map { $0.isBusy || $0.hasOpenRecording } ?? false)
                || (transcription?.isBusy ?? false)
                || (integrations.map { $0.inferenceQueue.running != nil || !$0.inferenceQueue.waiting.isEmpty } ?? false)
        })
        modelUnloader.start()
        self.modelUnloader = modelUnloader
        let windowShield = WindowShield(appLock: appLock, settings: settings)
        windowShield.start()
        self.windowShield = windowShield
        appLock.onUnlockFailed = { [weak appModel] reason in
            appModel?.noteUnlockFailure(reason)
            SpokenNotice.post(reason)
        }
        appLock.onLocked = { [weak appModel] in
            appModel?.access.reset()
            appModel?.recordAudit(.appLocked)
            SpokenNotice.post(MenuBarPanel.Strings.locked)
        }
        _appLock = StateObject(wrappedValue: appLock)

        // Background summaries: only when nothing else is using the model, no
        // recording or transcription is running and the app is unlocked. The
        // notes "Write the summary after recording" asks for wait the same way.
        integrations.digestScheduler.drafter = AutoNoteDrafter(
            appModel: appModel, integrations: integrations, settings: settings)
        integrations.digestScheduler.attach(
            context: { [weak appModel, weak integrations] in
                guard let appModel, let integrations, let store = appModel.store else { return nil }
                return DigestScheduler.Context(
                    store: store, patients: appModel.patients, service: integrations.makeAssistantService())
            },
            activity: { [weak recorder, weak transcription, weak appLock, weak encryption] in
                DigestActivity(
                    locked: (appLock?.isLocked ?? true) || (encryption?.isConverting ?? false),
                    recording: recorder?.isBusy ?? false,
                    transcribing: transcription?.isBusy ?? false,
                    lowPowerMode: PowerSource.isLowPowerMode,
                    onBattery: PowerSource.isOnBattery,
                    thermalPressure: PowerSource.isUnderThermalPressure
                )
            }
        )
    }

    private var mainWindow: some View {
        RootView()
            .noWritingTools()
            .background(MainWindowCapture())
            .environmentObject(settings)
            .environmentObject(appModel)
            .environmentObject(integrations)
            .environmentObject(updateService)
            .environmentObject(recorder)
            .environmentObject(transcription)
            .environmentObject(encryption)
            .environmentObject(exports)
            .environmentObject(license)
            .sheet(isPresented: showFirstRun, onDismiss: offerDataFolderMove) {
                LaunchSheet(folderUnavailable: settings.dataFolderUnavailable, setupIsDue: { setupPresentation.wrappedValue })
                    .noWritingTools()
                    .environmentObject(settings)
                    .environmentObject(appModel)
                    .environmentObject(integrations)
                    // A sheet gets a fresh environment on macOS, so the
                    // objects FirstRunView (and the encryption setup sheet it
                    // presents) reads must be injected here explicitly.
                    .environmentObject(encryption)
                    .environmentObject(license)
            }
            .sheet(isPresented: Binding(
                get: { DataFolderPolicy.presentsMoveSheet(requested: showDataFolderMove, appLocked: appLock.isLocked) },
                // Hidden by the app lock: keep the request so it shows again after unlock.
                set: { if !$0 && !appLock.isLocked { showDataFolderMove = false } }
            )) {
                DataFolderMoveView()
                    .environmentObject(settings)
                    .environmentObject(appModel)
                    .noWritingTools()
            }
            .frame(minWidth: 900, minHeight: 600)
            .onAppear(perform: offerDataFolderMove)
            .task {
                // Separate from the update check, so a slow one doesn't hold it up.
                Task { await revocations.refreshIfDue() }
                if settings.autoCheckForUpdates {
                    await updateService.checkForUpdates()
                }
            }
            .onChange(of: license.licenseCoversCurrentTerms, initial: true) { _, covers in
                FirstRunGate.recordAcceptanceCoveredByLicense(
                    settings: settings, covers: covers, token: license.status.token)
            }
            .onChange(of: scenePhase) { _, phase in
                // An expiry that passed while the app was open takes effect now.
                if phase == .active { license.refresh() }
                // Activation can trigger another update check. AppLock
                // handles hide (when enabled), idle, sleep, and screen lock.
                if phase == .active, settings.autoCheckForUpdates {
                    Task { await updateService.checkForUpdates() }
                }
                if phase == .active {
                    Task { await revocations.refreshIfDue() }
                }
            }
            .spotlightContinuation(enabled: appModel.featureRegistry.contains(id: SpotlightFeatureModule.id))
            .modifier(LockCover(appLock: appLock, encryption: encryption, settings: settings, appModel: appModel))
    }

    var body: some Scene {
        WindowGroup(id: MainWindow.id) {
            // While hosting unit tests the app shares the user's container and
            // settings: it must not open their records or save its window
            // layout (the sidebar split) over theirs.
            if TestHost.showsMainWindow() {
                mainWindow
            }
        }
        .commands {
            CommandGroup(replacing: .newItem) {}
            // View > Show/Hide Sidebar (⌃⌘S).
            CommandGroup(replacing: .sidebar) {
                Button(SidebarToggle.title(shown: settings.sidebarShown)) { SidebarToggle.toggle(settings) }
                    .keyboardShortcut(AppHotkey.toggleSidebar)
            }
            // Stock File > Close Window (⌘W). Stated explicitly so it's always
            // present and works for the main, Doctor and Settings windows alike.
            CommandGroup(replacing: .saveItem) {
                Button("Close Window") {
                    NSApp.keyWindow?.performClose(nil)
                }
                .keyboardShortcut(AppHotkey.closeWindow)
            }
            // Put a real "Check for Updates…" in the app menu, next to About,
            // so updates aren't only a silent on-launch check.
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") {
                    Task { await updateService.checkForUpdates(force: true) }
                }
            }
            // "Aletheia Doctor…" in the Help menu: the on-demand health check
            // (see DoctorFeatureModule). Also reachable from Settings and from the
            // database-unavailable banner.
            CommandGroup(after: .help) {
                Button("Keyboard Shortcuts") {
                    openWindow(id: ShortcutsWindow.id)
                }
                .keyboardShortcut(AppHotkey.showShortcuts)
                if appModel.featureRegistry.contains(id: DoctorFeatureModule.id) {
                    Button("Aletheia Doctor…") {
                        openWindow(id: DoctorFeatureModule.windowID)
                    }
                    .disabled(LockCoverPolicy.commandDisabled(.openDoctor, isLocked: appLock.isLocked))
                }
                Divider()
                // The feedback form on astrealabs.com, in the browser.
                Button("Report a Bug…") { NSWorkspace.shared.open(FeedbackLink.url(.bug)) }
                Button("Request a Feature…") { NSWorkspace.shared.open(FeedbackLink.url(.feature)) }
            }
        }

        // The patient-wide chat. A window, not a sheet, so it resizes, goes full
        // screen and closes with ⌘W. It carries the same lock covers as the main
        // window, since it shows patient data.
        WindowGroup("Ask About This Patient", id: PatientChatWindow.windowID, for: UUID.self) { $patientID in
            PatientChatWindow(patientID: patientID)
                .noWritingTools()
                .environmentObject(settings)
                .environmentObject(appModel)
                .environmentObject(integrations)
                .environmentObject(recorder)
                .modifier(LockCover(appLock: appLock, encryption: encryption, settings: settings, appModel: appModel))
        }
        .defaultSize(width: 920, height: 720)

        // The Doctor window (production tier). A separate window, not a sheet, so
        // it stays reachable when the main window is busy or showing an error.
        Window("Aletheia Doctor", id: DoctorFeatureModule.windowID) {
            DoctorView()
                .noWritingTools()
                .environmentObject(settings)
                .environmentObject(updateService)
                .environmentObject(recorder)
                .environmentObject(appModel)
                .environmentObject(integrations)
                .environmentObject(encryption)
                .modifier(LockCover(appLock: appLock, encryption: encryption, settings: settings, appModel: appModel))
        }
        .defaultSize(width: 620, height: 640)

        // The Keyboard Shortcuts window lists keys only, but follows the same
        // lock presentation as every other app window.
        Window("Keyboard Shortcuts", id: ShortcutsWindow.id) {
            ShortcutsView()
                .noWritingTools()
                .modifier(LockCover(appLock: appLock, encryption: encryption, settings: settings, appModel: appModel))
        }
        .defaultSize(width: 460, height: 560)

        // Gives the standard "Settings…" (⌘,) item in the app menu — the macOS
        // home every Mac user reaches for — backed by the same AppSettings the
        // in-window Settings sheet uses.
        Settings {
            SettingsView()
                .noWritingTools()
                .environmentObject(settings)
                .environmentObject(appModel)
                .environmentObject(integrations)
                .environmentObject(updateService)
                .environmentObject(encryption)
                .environmentObject(license)
                .environmentObject(exports)
                .modifier(LockCover(appLock: appLock, encryption: encryption, settings: settings, appModel: appModel))
        }

        MenuBarExtra(MenuBarPanel.iconName(isRecording: recorder.isRecording, isPaused: recorder.isPaused), systemImage: menuBarSymbol) {
            RecordingMenuBar()
                .noWritingTools()
                .environmentObject(recorder)
                .environmentObject(transcription)
                .environmentObject(appModel)
                .environmentObject(settings)
                .environmentObject(integrations)
                .environmentObject(appLock)
        }
        .menuBarExtraStyle(.window)
    }

    /// The menu-bar icon reflects recording state at a glance: a filled red dot
    /// while recording, paused while paused, and a neutral waveform when idle.
    private var menuBarSymbol: String {
        MenuBarPanel.iconSymbol(isRecording: recorder.isRecording, isPaused: recorder.isPaused)
    }

    /// Setup, or the notice that the data folder can't be reached (see `LaunchSheet`).
    private var showFirstRun: Binding<Bool> {
        let setup = setupPresentation
        return Binding(get: { settings.dataFolderUnavailable || setup.wrappedValue }, set: { _ in })
    }

    private var setupPresentation: Binding<Bool> {
        FirstRunGate.presentation(settings: settings, licenseCoversCurrentTerms: { license.licenseCoversCurrentTerms })
    }

    /// Asks to move a data folder that is open but kept in a place it shouldn't be.
    private func offerDataFolderMove() {
        showDataFolderMove = settings.dataRootURL != nil && settings.dataRootVerdict != .ok
    }
}

/// Covers a window's content until the user is allowed to see patient data:
/// the app lock (Touch ID / password), then the passphrase for an encrypted
/// folder. Applied to every window that shows patient data.
private struct LockCover: ViewModifier {
    @ObservedObject var appLock: AppLock
    @ObservedObject var encryption: EncryptionManager
    @ObservedObject var settings: AppSettings
    @ObservedObject var appModel: AppModel

    func body(content: Content) -> some View {
        let covers = LockCoverPolicy.cover(
            appLocked: appLock.isLocked,
            hasDataFolder: settings.dataRootURL != nil,
            encryption: encryption.state
        )
        let unlocked = LockCoverPolicy.contentInteractionEnabled(isLocked: appLock.isLocked)
        let interactive = unlocked && !covers.contains(.converting)
        return content
            .environment(\.lockGeneration, appLock.lockGeneration)
            .environment(\.isPatientContentCovered, !covers.isEmpty)
            // While locked the cover is only a picture: take away hit testing,
            // keyboard focus and Accessibility from what is underneath it.
            .allowsHitTesting(interactive)
            .disabled(!interactive)
            // Under any cover, so VoiceOver finds the passphrase prompt and not the
            // page behind it. Not `disabled` too: setup, a sheet of this window, may
            // still be open over that prompt.
            .accessibilityHidden(!covers.isEmpty)
            .onChange(of: appLock.isLocked) { _, locked in
                guard LockCoverPolicy.resignsFirstResponder(onLockChangingTo: locked) else { return }
                for window in NSApp.windows { window.makeFirstResponder(nil) }
            }
            // Tier-2: an encrypted folder needs its passphrase once per launch
            // before its notes can be read or written. Added first so Tier-1
            // (added last) draws above it when both covers apply.
            .overlay {
                Group {
                    if covers.contains(.passphrase) {
                        FolderUnlockView()
                            .environmentObject(encryption)
                            .environmentObject(settings)
                            .environmentObject(appModel)
                            .transition(.opacity)
                    }
                    if covers.contains(.keystoreMissing) {
                        EncryptionKeystoreMissingView()
                            .environmentObject(encryption)
                            .environmentObject(settings)
                            .environmentObject(appModel)
                            .transition(.opacity)
                    }
                    if covers.contains(.converting) {
                        EncryptionConversionView()
                            .environmentObject(encryption)
                            .transition(.opacity)
                    }
                }
                // Behind the app lock too, when both apply.
                .disabled(!unlocked)
                .accessibilityHidden(!unlocked)
            }
            // Tier-1 protection: applied last so LockView always sits on top of
            // everything, including the passphrase sheet.
            .overlay {
                if covers.contains(.appLock) {
                    LockView()
                        .environmentObject(appLock)
                        .environmentObject(settings)
                        .transition(.opacity)
                }
            }
    }
}
