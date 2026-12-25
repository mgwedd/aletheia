import Foundation

/// Whisper model choices, ordered smallest/fastest to largest/most accurate.
/// whisper.cpp runs entirely on-device (no network, no CLI), on the GPU via
/// Metal on Apple silicon and on the CPU on Intel. Larger models are slower per minute of audio and more accurate.
enum WhisperModel: String, CaseIterable, Identifiable, Codable, Hashable {
    case baseEn = "base.en"
    case smallEn = "small.en"
    case mediumEn = "medium.en"
    case largeV3 = "large-v3"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .baseEn: return "Base (English) — fastest, least accurate"
        case .smallEn: return "Small (English) — fast, good accuracy"
        case .mediumEn: return "Medium (English) — slower, more accurate"
        case .largeV3: return "Large v3 (multilingual) — slowest, most accurate"
        }
    }

    var approximateSizeMB: Int {
        switch self {
        case .baseEn: return 148
        case .smallEn: return 488
        case .mediumEn: return 1530
        case .largeV3: return 3100
        }
    }

    var fileName: String { "ggml-\(rawValue).bin" }

    var shortName: String {
        switch self {
        case .baseEn: return "Base"
        case .smallEn: return "Small"
        case .mediumEn: return "Medium"
        case .largeV3: return "Large v3"
        }
    }

    /// Whisper's weights are released by OpenAI under the MIT License.
    var licenseName: String { "MIT License" }

    /// Where that license can be read (opened in the user's browser).
    var licenseURL: URL { URL(string: "https://github.com/openai/whisper/blob/main/LICENSE")! }
}

/// Idle auto-lock choices offered in Settings (HIPAA §164.312(a)(2)(iii)
/// "automatic logoff"). The raw value is the timeout in minutes; `.off` (0)
/// disables idle auto-lock regardless of how long the app sits untouched.
enum IdleAutoLockTimeout: Int, CaseIterable, Identifiable, Codable, Hashable {
    case off = 0
    case oneMinute = 1
    case fiveMinutes = 5
    case fifteenMinutes = 15
    case thirtyMinutes = 30
    case sixtyMinutes = 60

    var id: Int { rawValue }

    /// New installs lock after 15 minutes of inactivity. An explicit Never
    /// choice remains available and persists.
    static let defaultTimeout: IdleAutoLockTimeout = .fifteenMinutes

    var displayName: String {
        switch self {
        case .off: return "Never"
        case .oneMinute: return "1 minute"
        default: return "\(rawValue) minutes"
        }
    }
}

/// How long Aletheia sits idle before the built-in model is unloaded to free
/// memory (`ModelIdleUnloader`). The raw value is the timeout in minutes.
enum ModelUnloadTimeout: Int, CaseIterable, Identifiable, Hashable {
    case fiveMinutes = 5
    case tenMinutes = 10
    case fifteenMinutes = 15

    var id: Int { rawValue }

    static let defaultTimeout: ModelUnloadTimeout = .tenMinutes

    var displayName: String { "\(rawValue) minutes" }
}

/// All persisted app preferences. Backed by UserDefaults; nothing here is
/// sensitive (no credentials — everything the app talks to is local).
///
/// Not actor-isolated: every mutation here happens synchronously in
/// response to a direct user action (a button, a picker), so it follows
/// SwiftUI's usual "UI state changes happen on the main thread by
/// convention" pattern rather than opting into strict actor checking.
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    private enum Keys {
        static let dataRootBookmark = "dataRootBookmark"
        static let usesStandardDataRoot = "usesStandardDataRoot"
        static let whisperModel = "whisperModel"
        static let assistantBackend = "assistantBackend"
        static let llamaModel = "llamaModel"
        static let systemPrompt = "systemPrompt"
        static let hasCompletedFirstRun = "hasCompletedFirstRun"
        static let hasSeenHeadphonesTip = "hasSeenHeadphonesTip"
        static let autoCheckForUpdates = "autoCheckForUpdates"
        static let spotlightIndexingEnabled = "spotlightIndexingEnabled"
        static let appLockEnabled = "appLockEnabled"
        static let idleAutoLockMinutes = "idleAutoLockMinutes"
        static let modelUnloadMinutes = "modelUnloadMinutes"
        static let lockWhenHidden = "lockWhenHidden"
        static let hideFromScreenSharing = "hideFromScreenSharing"
        static let recordingConsentPolicy = "recordingConsentPolicy"
        static let acceptedLegalVersion = "acceptedLegalVersion"
        static let acceptedLegalDate = "acceptedLegalDate"
        static let licenseToken = "licenseToken"
        static let revokedLicenseIDs = "revokedLicenseIDs"
        static let lastRevocationIssuedAt = "lastRevocationIssuedAt"
        static let lastRevocationCheck = "lastRevocationCheck"
        static let licenseGrandfathered = "licenseGrandfathered"
        static let progressNoteFormat = "progressNoteFormat"
        /// Stored under its old name, so a depth chosen before the rename still loads.
        static let noteDepth = "summaryVerbosity"
        static let askDepth = "askDepth"
        static let includeCommentsInDrafts = "includeCommentsInDrafts"
        static let notificationsShowPatientNames = "notificationsShowPatientNames"
        static let skipSingleNoteExportConfirmation = "skipSingleNoteExportConfirmation"
        static let transcriptSplitRatio = "transcriptSplitRatio"
        static let sidebarWidth = "sidebarWidth"
        static let sidebarShown = "sidebarShown"
        static let includePatientBackground = "includePatientBackground"
        static let noteInstructions = "noteInstructions"
        static let modelSpeeds = "modelSpeeds"
        static let noteEffort = "noteEffort"
        static let riskPhrases = "riskPhrases"
        static let sessionChatEffort = "sessionChatEffort"
        static let patientChatEffort = "patientChatEffort"
        static let summariesPaused = "summariesPaused"
        static let prepareSummariesOnBattery = "prepareSummariesOnBattery"
        static let summarizesAfterRecording = "summarizesAfterRecording"
        static let localEncryptedBackupEnabled = "localEncryptedBackupEnabled"
        static let keepAudioRecordings = "keepAudioRecordings"
        static let autoTranscribeAfterRecording = "autoTranscribeAfterRecording"
        static let appearance = "appearance"
        static let debugDiagnosticsEnabled = "debugDiagnosticsEnabled"
        static let keepDataOutOfSystemBackups = BackupExclusion.defaultsKey
        static let dismissedDamagedRecordIDs = "dismissedDamagedRecordIDs"
    }

    private let defaults: UserDefaults

    @Published var dataRootURL: URL? {
        // Re-assert the backup-exclusion policy whenever the folder in use changes
        // (not run for the assignments made inside `init`).
        didSet { applyBackupExclusion() }
    }
    @Published private(set) var dataRootVerdict: DataFolderPolicy.Verdict = .ok
    /// The saved data folder couldn't be opened at launch.
    private var savedDataFolderMissing = false
    /// A data folder was chosen but can't be reached: its disk isn't connected,
    /// or the folder was moved. The choice stays saved until another folder is
    /// chosen; `reconnectDataFolder` tries it again.
    var dataFolderUnavailable: Bool { dataRootURL == nil && savedDataFolderMissing }
    /// Why the data folder can't be changed right now, or nil. Set at launch
    /// (see `DataFolderChange`).
    var dataFolderChangeRefusal: () -> String? = { nil }
    /// Called just before another folder is taken up, while this one can still be
    /// written: choosing a folder gives up the sandbox's access to the one before.
    var dataFolderWillChange: () -> Void = {}
    @Published var whisperModel: WhisperModel {
        didSet { defaults.set(whisperModel.rawValue, forKey: Keys.whisperModel) }
    }
    @Published var assistantBackend: AssistantBackend {
        didSet {
            defaults.set(assistantBackend.rawValue, forKey: Keys.assistantBackend)
            if assistantBackend != oldValue { LlamaRuntime.unloadAll() }
        }
    }
    @Published var llamaModel: LlamaModel {
        didSet {
            defaults.set(llamaModel.rawValue, forKey: Keys.llamaModel)
            if llamaModel != oldValue { LlamaRuntime.unloadAll() }
        }
    }
    /// The system prompt prepended to every LLM request. Defaults to
    /// `Prompts.defaultSystemPrompt`; fully editable (and resettable) in Settings.
    @Published var systemPrompt: String {
        didSet { defaults.set(systemPrompt, forKey: Keys.systemPrompt) }
    }
    @Published var hasCompletedFirstRun: Bool {
        didSet { defaults.set(hasCompletedFirstRun, forKey: Keys.hasCompletedFirstRun) }
    }
    /// Whether the headphones tip (`HeadphonesTip`) was shown before a first recording.
    @Published var hasSeenHeadphonesTip: Bool {
        didSet { defaults.set(hasSeenHeadphonesTip, forKey: Keys.hasSeenHeadphonesTip) }
    }
    /// Whether to check for software updates automatically on launch and when the app
    /// becomes active. On by default. When off, updates are only checked when the
    /// user clicks "Check for Updates" in Settings.
    @Published var autoCheckForUpdates: Bool {
        didSet { defaults.set(autoCheckForUpdates, forKey: Keys.autoCheckForUpdates) }
    }
    /// Off by default: putting patient names into system-wide Spotlight is a
    /// privacy trade-off (anyone at the Mac can see them), so the user opts in.
    @Published var spotlightIndexingEnabled: Bool {
        didSet {
            defaults.set(spotlightIndexingEnabled, forKey: Keys.spotlightIndexingEnabled)
            audited(AuditedSettings.spotlight, from: oldValue, to: spotlightIndexingEnabled)
        }
    }
    /// When recording consent is asked for, unless a patient has a policy of
    /// their own (see `RecordingConsent`).
    @Published var recordingConsentPolicy: ConsentPolicy {
        didSet {
            defaults.set(recordingConsentPolicy.rawValue, forKey: Keys.recordingConsentPolicy)
            audited(AuditedSettings.recordingConsentPolicy, from: oldValue, to: recordingConsentPolicy)
        }
    }
    /// Receives the note for each change to a security-relevant setting; set by
    /// the composition root to write it to the activity log.
    var onAuditedChange: ((AuditDetail) -> Void)?

    /// The one route a security-relevant setting's `didSet` takes to the log.
    func audited<Value: Equatable>(_ setting: AuditedSetting<Value>, from old: Value, to new: Value) {
        guard old != new else { return }
        onAuditedChange?(.setting(setting, new))
    }

    /// Require Touch ID / the login password to open the app (see `AppLock`).
    @Published var appLockEnabled: Bool {
        didSet {
            defaults.set(appLockEnabled, forKey: Keys.appLockEnabled)
            audited(AuditedSettings.appLock, from: oldValue, to: appLockEnabled)
        }
    }
    @Published var lockWhenHidden: Bool {
        didSet {
            defaults.set(lockWhenHidden, forKey: Keys.lockWhenHidden)
            audited(AuditedSettings.lockWhenHidden, from: oldValue, to: lockWhenHidden)
        }
    }
    @Published var hideFromScreenSharing: Bool {
        didSet {
            defaults.set(hideFromScreenSharing, forKey: Keys.hideFromScreenSharing)
            audited(AuditedSettings.hideFromScreenSharing, from: oldValue, to: hideFromScreenSharing)
        }
    }
    /// Temporary exception; always resets at launch.
    @Published var allowScreenSharingThisSession = false
    /// Keeps the Set up Aletheia sheet up until Finish setup; resets at launch.
    @Published var setupSheetHeldOpen = false
    /// HIPAA §164.312(a)(2)(iii) "automatic logoff": how many minutes of
    /// inactivity before `AppLock` re-engages, one of `IdleAutoLockTimeout`'s
    /// `allCases` values. `0` means "Never" (idle auto-lock off). Only takes
    /// effect while `appLockEnabled` is on — locking requires the Touch ID /
    /// password gate to exist in the first place.
    @Published var idleAutoLockMinutes: Int {
        didSet {
            defaults.set(idleAutoLockMinutes, forKey: Keys.idleAutoLockMinutes)
            audited(AuditedSettings.idleTimeout, from: oldValue, to: idleAutoLockMinutes)
        }
    }
    /// Minutes Aletheia must sit idle before the built-in model is unloaded to
    /// free memory, one of `ModelUnloadTimeout`'s values (10 by default).
    @Published var modelUnloadMinutes: Int {
        didSet { defaults.set(modelUnloadMinutes, forKey: Keys.modelUnloadMinutes) }
    }
    /// The clinical documentation format the "Generate note" action defaults to.
    /// A plain summary out of the box (`ProgressNoteFormat.default`); a therapist who
    /// wants a payer-ready structure picks SOAP/DAP/BIRP here or per session.
    @Published var progressNoteFormat: ProgressNoteFormat {
        didSet { defaults.set(progressNoteFormat.rawValue, forKey: Keys.progressNoteFormat) }
    }
    /// How much a generated note says (`AnswerDepth`). Natural by default.
    @Published var noteDepth: AnswerDepth {
        didSet { defaults.set(noteDepth.rawValue, forKey: Keys.noteDepth) }
    }
    /// The depth a new Ask conversation (session or patient) starts at; each
    /// chat can change its own from the Ask bar. Natural by default.
    @Published var askDepth: AnswerDepth {
        didSet { defaults.set(askDepth.rawValue, forKey: Keys.askDepth) }
    }
    /// Whether transcript margin comments are included when drafting progress notes.
    /// On by default.
    @Published var includeCommentsInDrafts: Bool {
        didSet { defaults.set(includeCommentsInDrafts, forKey: Keys.includeCommentsInDrafts) }
    }
    /// Skips the "not encrypted" question for exporting one session's note. Never
    /// applies to a session with its transcript, a patient's records or all records.
    @Published var skipSingleNoteExportConfirmation: Bool {
        didSet { defaults.set(skipSingleNoteExportConfirmation, forKey: Keys.skipSingleNoteExportConfirmation) }
    }
    /// Whether system notifications name the patient and session date. Off by
    /// default: banners show on the lock screen and macOS keeps them.
    @Published var notificationsShowPatientNames: Bool {
        didSet { defaults.set(notificationsShowPatientNames, forKey: Keys.notificationsShowPatientNames) }
    }
    /// The share of the session pane the transcript takes beside its comments
    /// (the rest is the comments). Where the divider was last dragged.
    @Published var transcriptSplitRatio: Double {
        didSet { defaults.set(transcriptSplitRatio, forKey: Keys.transcriptSplitRatio) }
    }
    /// The patients sidebar's width, where its edge was last dragged.
    @Published var sidebarWidth: Double {
        didSet { defaults.set(sidebarWidth, forKey: Keys.sidebarWidth) }
    }
    /// Whether the patients sidebar is showing (View > Show/Hide Sidebar).
    @Published var sidebarShown: Bool {
        didSet { defaults.set(sidebarShown, forKey: Keys.sidebarShown) }
    }
    /// Whether the patient's clinical history, profile notes, and medications are included in AI context.
    /// On by default.
    @Published var includePatientBackground: Bool {
        didSet { defaults.set(includePatientBackground, forKey: Keys.includePatientBackground) }
    }
    /// Per-format replacements for the note prompt's instruction text, keyed by
    /// `ProgressNoteFormat.rawValue`. A missing key means the default.
    @Published var noteInstructions: [String: String] {
        didSet { defaults.set(noteInstructions, forKey: Keys.noteInstructions) }
    }
    /// Per-model read and write speeds measured on this Mac (tokens a second, a
    /// moving average), keyed by model tag. They give the progress line its
    /// "about 1 min left" once a model has run here.
    @Published var modelSpeeds: [String: [String: Double]] {
        didSet { defaults.set(modelSpeeds, forKey: Keys.modelSpeeds) }
    }
    func speed(for model: String) -> ModelSpeed {
        ModelSpeed(stored: modelSpeeds[model] ?? [:])
    }
    func recordSpeeds(model: String, from stats: AIRunStats) {
        let updated = speed(for: model).folding(stats)
        if updated != speed(for: model) { modelSpeeds[model] = updated.stored }
    }
    /// How much effort each feature puts in (`AnswerEffort`), stored per
    /// feature. Unset, each starts at this Mac's recommendation.
    @Published var noteEffort: AnswerEffort {
        didSet { defaults.set(noteEffort.rawValue, forKey: Keys.noteEffort) }
    }
    @Published var sessionChatEffort: AnswerEffort {
        didSet { defaults.set(sessionChatEffort.rawValue, forKey: Keys.sessionChatEffort) }
    }
    @Published var patientChatEffort: AnswerEffort {
        didSet { defaults.set(patientChatEffort.rawValue, forKey: Keys.patientChatEffort) }
    }
    /// The user paused background summaries (`DigestScheduler`); they stay
    /// paused across launches until resumed.
    @Published var summariesPaused: Bool {
        didSet { defaults.set(summariesPaused, forKey: Keys.summariesPaused) }
    }
    /// Whether background summaries may be prepared while the Mac runs on
    /// battery. Off by default: they use the local model and drain it. Low
    /// Power Mode still pauses them either way.
    @Published var prepareSummariesOnBattery: Bool {
        didSet { defaults.set(prepareSummariesOnBattery, forKey: Keys.prepareSummariesOnBattery) }
    }
    /// Whether a recording's summary (its progress note) is written on its own
    /// once the recording is transcribed, as a draft, with a notification when
    /// it is ready. Off by default; first run suggests it on Intel Macs, where a
    /// note takes minutes. Background work: it waits like the summaries do.
    @Published var summarizesAfterRecording: Bool {
        didSet { defaults.set(summarizesAfterRecording, forKey: Keys.summarizesAfterRecording) }
    }
    /// Phrases whose lines a long session's note always includes first (and warns
    /// about if they don't fit). Plain text, not PHI. Never set means the built-in
    /// defaults; an empty list is the user's own choice of none. A list equal to the
    /// defaults is stored as "never set", so a later change to the defaults reaches
    /// anyone who hasn't edited them.
    @Published var riskPhrases: [String] {
        didSet {
            if riskPhrases == LongSessionNote.defaultRiskPhrases {
                defaults.removeObject(forKey: Keys.riskPhrases)
            } else {
                defaults.set(riskPhrases, forKey: Keys.riskPhrases)
            }
        }
    }
    /// Adds a phrase (trimmed; ignored if empty or already listed, ignoring case).
    func addRiskPhrase(_ text: String) {
        let phrase = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = RiskPhraseMatcher.normalized(phrase)
        guard !key.isEmpty, !riskPhrases.contains(where: { RiskPhraseMatcher.normalized($0) == key }) else { return }
        riskPhrases.append(phrase)
    }
    func resetRiskPhrases() { riskPhrases = LongSessionNote.defaultRiskPhrases }
    /// Saves custom instructions for a format; text that is empty or equal to
    /// the default removes the override.
    func setNoteInstructions(_ text: String, for format: ProgressNoteFormat) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let previous = noteInstructions[format.rawValue]
        if trimmed.isEmpty || trimmed == Prompts.defaultInstructions(for: format) {
            noteInstructions[format.rawValue] = nil
        } else {
            noteInstructions[format.rawValue] = trimmed
        }
        if noteInstructions[format.rawValue] != previous {
            onAuditedChange?(.noteInstructions(format, customized: noteInstructions[format.rawValue] != nil))
        }
    }
    /// Set once "Back up now" has written an end-to-end-encrypted archive. Shown
    /// in the security overview; Time Machine of the data folder stays the
    /// baseline local backup.
    @Published var localEncryptedBackupEnabled: Bool {
        didSet { defaults.set(localEncryptedBackupEnabled, forKey: Keys.localEncryptedBackupEnabled) }
    }
    /// Opt-in: keep a session's raw audio (`mic.caf` / `call.caf`) on disk after
    /// it has been transcribed. Off by default (transcript-only) — the recording
    /// is the most sensitive artifact a session produces, so it is discarded once
    /// the transcript exists. Kept audio is only ever retained as ciphertext:
    /// `AudioRetentionPolicy` requires at-rest encryption to also be on, so this
    /// toggle has no effect while encryption is off (see `SettingsView` and
    /// `SessionDetailView.transcribe()`).
    @Published var keepAudioRecordings: Bool {
        didSet { defaults.set(keepAudioRecordings, forKey: Keys.keepAudioRecordings) }
    }
    /// Start transcribing a session as soon as its recording is stopped, so the
    /// transcript is ready without pressing Transcribe. On unless turned off.
    @Published var autoTranscribeAfterRecording: Bool {
        didSet { defaults.set(autoTranscribeAfterRecording, forKey: Keys.autoTranscribeAfterRecording) }
    }
    /// Light, Dark, or follow the system. Applied app-wide as soon as it changes
    /// (and at launch, by `AppDelegate`).
    @Published var appearance: AppearancePreference {
        didSet {
            defaults.set(appearance.rawValue, forKey: Keys.appearance)
            appearance.apply()
        }
    }
    /// Shows the call-audio triage readout on the recording screen
    /// (`CallAudioDebugView`). Off by default; permission and stream state only.
    @Published var debugDiagnosticsEnabled: Bool {
        didSet { defaults.set(debugDiagnosticsEnabled, forKey: Keys.debugDiagnosticsEnabled) }
    }
    /// Keep the data folder out of Time Machine and iCloud's device backup (via
    /// `isExcludedFromBackup`). On by default (the app keeps its own encrypted
    /// backup archives). The key is only
    /// written when the user flips the toggle, so an unset key means "use the
    /// default" (`BackupExclusion.resolvedExclusion`). Applied to the folder
    /// whenever this changes, at launch, or when the data root is set.
    @Published var keepDataOutOfSystemBackups: Bool {
        didSet {
            defaults.set(keepDataOutOfSystemBackups, forKey: Keys.keepDataOutOfSystemBackups)
            applyBackupExclusion()
        }
    }
    /// IDs of damaged or unreadable records explicitly dismissed by the user from notices.
    @Published var dismissedDamagedRecordIDs: Set<String> {
        didSet {
            defaults.set(Array(dismissedDamagedRecordIDs), forKey: Keys.dismissedDamagedRecordIDs)
        }
    }
    func isDamagedRecordDismissed(id: String) -> Bool {
        dismissedDamagedRecordIDs.contains(id)
    }
    func dismissDamagedRecord(id: String) {
        dismissedDamagedRecordIDs.insert(id)
    }
    func undismissDamagedRecord(id: String) {
        dismissedDamagedRecordIDs.remove(id)
    }
    /// The version of the Terms/Privacy Policy the user accepted (see `Legal`).
    /// Empty until accepted. Persisted locally so the practice has a record that
    /// the terms were accepted, and which version, before the app could be used.
    @Published private(set) var acceptedLegalVersion: String {
        didSet { defaults.set(acceptedLegalVersion, forKey: Keys.acceptedLegalVersion) }
    }
    /// The pasted license token (`ALET1.…`). It is signed, not secret, so it
    /// lives in preferences like any other setting. Empty until entered. Checked
    /// offline by `LicenseState`.
    @Published var licenseToken: String {
        didSet { defaults.set(licenseToken, forKey: Keys.licenseToken) }
    }
    /// License ids named by the newest accepted revocation list (see
    /// `RevocationList`); kept so a revocation still holds after a relaunch.
    @Published var revokedLicenseIDs: [String] {
        didSet { defaults.set(revokedLicenseIDs, forKey: Keys.revokedLicenseIDs) }
    }
    /// True for an install that finished setup before license keys existed. Decided
    /// once, on the first launch of a build that knows about licenses, and never
    /// changed: such an install keeps recording and AI without a key.
    let licenseGrandfathered: Bool

    /// The `iat` (Unix seconds) of the newest accepted revocation list; an older
    /// list is ignored so a stale one cannot be replayed. 0 = none accepted yet.
    @Published var lastRevocationIssuedAt: Int {
        didSet { defaults.set(lastRevocationIssuedAt, forKey: Keys.lastRevocationIssuedAt) }
    }
    /// When the revocation list was last asked for (whatever the outcome), so it
    /// is fetched at most once a day across launches. nil = never.
    @Published var lastRevocationCheck: Date? {
        didSet { defaults.set(lastRevocationCheck, forKey: Keys.lastRevocationCheck) }
    }
    /// When the current terms were accepted, recorded locally alongside the
    /// version. `nil` until accepted. Never leaves this Mac.
    @Published private(set) var acceptedLegalDate: Date? {
        didSet { defaults.set(acceptedLegalDate?.timeIntervalSince1970 ?? 0, forKey: Keys.acceptedLegalDate) }
    }

    /// What this Mac can comfortably run, and the model sizes recommended for
    /// it. Computed once at launch and surfaced in setup so defaults match the
    /// hardware instead of a one-size-fits-all guess.
    let hardware: HardwareCapabilities
    let recommendation: ModelRecommendation

    /// Settings from an older version that no longer exist; cleared on load.
    static let retiredKeys = [
        "ollamaModelName", // legacy-key
        "ollamaBaseURL", // legacy-key
    ]

    private static func removeRetiredKeys(from defaults: UserDefaults) {
        for key in retiredKeys { defaults.removeObject(forKey: key) }
    }

    private convenience init() {
        #if DEBUG
        if FixtureMode.isActive {
            // Stored, as a choice made in an earlier run would be, so it loads the same way.
            if let model = FixtureMode.scenario?.llamaModel { FixtureMode.defaults.set(model, forKey: Keys.llamaModel) }
            // Grandfathered stands in for a license; the scenario decides.
            FixtureMode.defaults.set(FixtureMode.scenario?.licenseOn ?? false, forKey: Keys.licenseGrandfathered)
            if FixtureMode.scenario?.dataFolderDisconnected == true {
                FixtureMode.defaults.set(Data("a folder on another disk".utf8), forKey: Keys.dataRootBookmark)
            }
            self.init(
                defaults: FixtureMode.defaults, hardware: FixtureMode.hardware,
                isDownloaded: FixtureMode.isDownloaded)
            FixtureMode.prepare(self)
            return
        }
        #endif
        self.init(defaults: Self.sharedDefaults) { LlamaRuntime.isDownloaded($0) }
    }

    /// The store behind `shared`: the app's own preferences, or, while the app
    /// hosts unit tests, a separate suite emptied at the start of each run. Tests
    /// change the shared settings (a restore picks a new data folder), and those
    /// changes must never reach the preferences a local build opens with.
    /// A Debug build outside tests uses its own suite (see `DebugBuildIsolation`).
    static let sharedDefaults: UserDefaults = {
        guard TestHost.isHostingTests() else {
            return DebugBuildIsolation.defaultsSuite().flatMap(UserDefaults.init(suiteName:)) ?? .standard
        }
        let suite = "com.astrealabs.aletheia.unit-tests"
        UserDefaults.standard.removePersistentDomain(forName: suite)
        return UserDefaults(suiteName: suite) ?? .standard
    }()

    /// Test seam: the shared instance uses `sharedDefaults`.
    /// `isDownloaded` says whether a model's weights are on this Mac.
    init(
        defaults: UserDefaults, hardware: HardwareCapabilities = .current(),
        isDownloaded: (LlamaModel) -> Bool = { _ in false }
    ) {
        self.defaults = defaults
        let recommendation = ModelAdvisor.recommend(for: hardware)
        self.hardware = hardware
        self.recommendation = recommendation

        // First launch picks defaults that fit the hardware; once the user has
        // chosen, their choice always wins.
        if let raw = defaults.string(forKey: Keys.whisperModel), let model = WhisperModel(rawValue: raw) {
            whisperModel = model
        } else {
            whisperModel = recommendation.whisperModel
        }
        // An unrecognised stored value (including one from an older version that
        // offered another engine) means the built-in engine.
        let storedBackend = defaults.string(forKey: Keys.assistantBackend)
        let backend = AssistantBackendResolver.preference(fromStored: storedBackend)
        if let storedBackend, storedBackend != backend.rawValue {
            defaults.set(backend.rawValue, forKey: Keys.assistantBackend)
        }
        assistantBackend = backend
        Self.removeRetiredKeys(from: defaults)
        let storedModel = defaults.string(forKey: Keys.llamaModel)
        if let raw = storedModel, let model = LlamaModel(rawValue: raw),
           model.isSupported(on: hardware) {
            // A chosen model that can no longer be downloaded and isn't here can't run.
            if model.isWithdrawn, !isDownloaded(model) {
                let replacement = LlamaModel.replacement(on: hardware, isDownloaded: isDownloaded)
                llamaModel = replacement
                defaults.set(replacement.rawValue, forKey: Keys.llamaModel)
            } else {
                llamaModel = model
            }
        } else if storedModel == nil,
                  let kept = LlamaModel.previousDefault(on: hardware, isDownloaded: isDownloaded) {
            // Never chosen, so it followed the old default: keep the model
            // already downloaded rather than switch to one that isn't.
            llamaModel = kept
            defaults.set(kept.rawValue, forKey: Keys.llamaModel)
        } else {
            let defaultModel = LlamaModel.recommended(for: hardware)
            llamaModel = defaultModel
            if storedModel != nil { defaults.set(defaultModel.rawValue, forKey: Keys.llamaModel) }
        }
        let savedPrompt = defaults.string(forKey: Keys.systemPrompt)
        systemPrompt = savedPrompt.flatMap { $0.isEmpty || Prompts.retiredSystemPrompts.contains($0) ? nil : $0 }
            ?? Prompts.defaultSystemPrompt
        hasCompletedFirstRun = defaults.bool(forKey: Keys.hasCompletedFirstRun)
        hasSeenHeadphonesTip = defaults.bool(forKey: Keys.hasSeenHeadphonesTip)
        localEncryptedBackupEnabled = defaults.bool(forKey: Keys.localEncryptedBackupEnabled)
        keepAudioRecordings = defaults.bool(forKey: Keys.keepAudioRecordings)
        autoTranscribeAfterRecording = Self.resolvedAutoTranscribe(in: defaults)
        appearance = defaults.string(forKey: Keys.appearance)
            .flatMap(AppearancePreference.init(rawValue:)) ?? .default
        // Default off when never set; an explicit stored choice is respected.
        // Assigning in `init` doesn't fire `didSet`, so this never writes the key.
        keepDataOutOfSystemBackups = BackupExclusion.resolvedExclusion(in: defaults)
        debugDiagnosticsEnabled = defaults.bool(forKey: Keys.debugDiagnosticsEnabled)
        spotlightIndexingEnabled = defaults.bool(forKey: Keys.spotlightIndexingEnabled)
        appLockEnabled = defaults.object(forKey: Keys.appLockEnabled) as? Bool ?? true
        lockWhenHidden = defaults.object(forKey: Keys.lockWhenHidden) as? Bool ?? true
        hideFromScreenSharing = defaults.object(forKey: Keys.hideFromScreenSharing) as? Bool ?? true
        recordingConsentPolicy = defaults.string(forKey: Keys.recordingConsentPolicy)
            .flatMap(ConsentPolicy.init(rawValue:)) ?? .default
        if let stored = defaults.object(forKey: Keys.idleAutoLockMinutes) as? Int,
           IdleAutoLockTimeout.allCases.map(\.rawValue).contains(stored) {
            idleAutoLockMinutes = stored
        } else {
            idleAutoLockMinutes = IdleAutoLockTimeout.defaultTimeout.rawValue
        }
        modelUnloadMinutes = (defaults.object(forKey: Keys.modelUnloadMinutes) as? Int)
            .flatMap(ModelUnloadTimeout.init(rawValue:))?.rawValue ?? ModelUnloadTimeout.defaultTimeout.rawValue
        if let raw = defaults.string(forKey: Keys.progressNoteFormat), let format = ProgressNoteFormat(rawValue: raw) {
            progressNoteFormat = format
        } else {
            progressNoteFormat = .default
        }
        noteDepth = defaults.string(forKey: Keys.noteDepth)
            .flatMap(AnswerDepth.init(rawValue:)) ?? .default
        askDepth = defaults.string(forKey: Keys.askDepth)
            .flatMap(AnswerDepth.init(rawValue:)) ?? .default
        includeCommentsInDrafts = defaults.object(forKey: Keys.includeCommentsInDrafts) as? Bool ?? true
        skipSingleNoteExportConfirmation = defaults.bool(forKey: Keys.skipSingleNoteExportConfirmation)
        notificationsShowPatientNames = defaults.object(forKey: Keys.notificationsShowPatientNames) as? Bool ?? false
        transcriptSplitRatio = TranscriptSplit.sanitized(
            ratio: defaults.object(forKey: Keys.transcriptSplitRatio) as? Double ?? TranscriptSplit.defaultRatio
        )
        sidebarWidth = Double(SidebarLayout.width(
            proposed: (defaults.object(forKey: Keys.sidebarWidth) as? Double).map { CGFloat($0) } ?? SidebarLayout.idealWidth))
        sidebarShown = defaults.object(forKey: Keys.sidebarShown) as? Bool ?? true
        includePatientBackground = defaults.object(forKey: Keys.includePatientBackground) as? Bool ?? true
        noteInstructions = defaults.dictionary(forKey: Keys.noteInstructions) as? [String: String] ?? [:]
        modelSpeeds = defaults.dictionary(forKey: Keys.modelSpeeds) as? [String: [String: Double]] ?? [:]
        riskPhrases = Self.loadRiskPhrases(from: defaults)
        noteEffort = defaults.string(forKey: Keys.noteEffort).flatMap(AnswerEffort.init(rawValue:)) ?? recommendation.effort
        sessionChatEffort = defaults.string(forKey: Keys.sessionChatEffort).flatMap(AnswerEffort.init(rawValue:)) ?? recommendation.effort
        patientChatEffort = defaults.string(forKey: Keys.patientChatEffort).flatMap(AnswerEffort.init(rawValue:)) ?? recommendation.effort
        summariesPaused = defaults.bool(forKey: Keys.summariesPaused)
        prepareSummariesOnBattery = defaults.bool(forKey: Keys.prepareSummariesOnBattery)
        summarizesAfterRecording = defaults.bool(forKey: Keys.summarizesAfterRecording)
        licenseToken = defaults.string(forKey: Keys.licenseToken) ?? ""
        revokedLicenseIDs = defaults.stringArray(forKey: Keys.revokedLicenseIDs) ?? []
        lastRevocationIssuedAt = defaults.integer(forKey: Keys.lastRevocationIssuedAt)
        lastRevocationCheck = defaults.object(forKey: Keys.lastRevocationCheck) as? Date
        if defaults.object(forKey: Keys.licenseGrandfathered) == nil {
            let finishedSetup = defaults.bool(forKey: Keys.hasCompletedFirstRun)
            let hasKey = !(defaults.string(forKey: Keys.licenseToken) ?? "").isEmpty
            defaults.set(finishedSetup && !hasKey, forKey: Keys.licenseGrandfathered)
        }
        licenseGrandfathered = defaults.bool(forKey: Keys.licenseGrandfathered)
        acceptedLegalVersion = defaults.string(forKey: Keys.acceptedLegalVersion) ?? ""
        let acceptedInterval = defaults.double(forKey: Keys.acceptedLegalDate)
        acceptedLegalDate = acceptedInterval > 0 ? Date(timeIntervalSince1970: acceptedInterval) : nil
        autoCheckForUpdates = defaults.object(forKey: Keys.autoCheckForUpdates) as? Bool ?? true
        if let savedDismissed = defaults.stringArray(forKey: Keys.dismissedDamagedRecordIDs) {
            dismissedDamagedRecordIDs = Set(savedDismissed)
        } else {
            dismissedDamagedRecordIDs = []
        }
        if let bookmarked = SecurityScopedBookmark.resolve(key: Keys.dataRootBookmark, defaults: defaults) {
            dataRootURL = bookmarked
        } else if defaults.bool(forKey: Keys.usesStandardDataRoot) {
            dataRootURL = Self.standardDataRoot
        } else {
            savedDataFolderMissing = defaults.data(forKey: Keys.dataRootBookmark) != nil
        }
        if let root = dataRootURL {
            dataRootVerdict = DataFolderPolicy.verdict(for: root)
        }
        // Re-assert the backup-exclusion policy on the resolved folder each launch
        // (best-effort: the folder may not be accessible yet this early).
        applyBackupExclusion()
    }

    /// The stored risk phrases; the built-in ones when the key was never set (an
    /// empty stored list stays empty).
    static func loadRiskPhrases(from defaults: UserDefaults) -> [String] {
        defaults.stringArray(forKey: Keys.riskPhrases) ?? LongSessionNote.defaultRiskPhrases
    }

    /// On when never chosen; an explicit stored choice is respected.
    static func resolvedAutoTranscribe(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: Keys.autoTranscribeAfterRecording) as? Bool ?? true
    }

    /// Called after the user picks (or creates) the data folder via NSOpenPanel.
    /// Persists a security-scoped bookmark so the sandboxed app can keep
    /// reading/writing that folder on future launches without re-prompting.
    func setDataRoot(_ url: URL) throws {
        if let refusal = dataFolderChangeRefusal() { throw DataFolderSelectionError.rejected(refusal) }
        let verdict = DataFolderPolicy.verdict(for: url)
        guard verdict == .ok else { throw DataFolderSelectionError.rejected(verdict.explanation) }
        if url.standardizedFileURL.path != dataRootURL?.standardizedFileURL.path { dataFolderWillChange() }
        try SecurityScopedBookmark.save(url: url, key: Keys.dataRootBookmark, defaults: defaults)
        defaults.set(false, forKey: Keys.usesStandardDataRoot)
        dataRootURL = url
        dataRootVerdict = .ok
        applyBackupExclusion()
    }

    static var standardDataRoot: URL {
        #if DEBUG
        if FixtureMode.isActive { return FixtureMode.root }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Aletheia", isDirectory: true)
            .appendingPathComponent(DebugBuildIsolation.dataFolderName(), isDirectory: true)
    }

    /// Opens the saved data folder again after it couldn't be reached at launch.
    /// False, with the saved choice untouched, while it still can't.
    func reconnectDataFolder(operations: SecurityScopedBookmark.Operations = .system) -> Bool {
        guard dataFolderUnavailable,
              let url = SecurityScopedBookmark.resolve(
                key: Keys.dataRootBookmark, defaults: defaults, operations: operations) else { return false }
        dataRootVerdict = DataFolderPolicy.verdict(for: url)
        dataRootURL = url
        return true
    }

    func useStandardDataRoot() throws {
        if let refusal = dataFolderChangeRefusal() { throw DataFolderSelectionError.rejected(refusal) }
        let root = Self.standardDataRoot
        let verdict = DataFolderPolicy.verdict(for: root)
        guard verdict == .ok else { throw DataFolderSelectionError.rejected(verdict.explanation) }
        try SecureFS.createDirectory(at: root)
        defaults.removeObject(forKey: Keys.dataRootBookmark)
        defaults.set(true, forKey: Keys.usesStandardDataRoot)
        dataRootURL = root
        dataRootVerdict = .ok
        applyBackupExclusion()
    }

    /// Applies the current `keepDataOutOfSystemBackups` choice to the data folder,
    /// so it's kept out of (or allowed back into) Time Machine and iCloud's device
    /// backup. Best-effort — a failure to write the flag never blocks the app.
    ///
    /// For an install that never chose (key absent) the default applies (excluded);
    /// an explicit stored choice is always respected.
    private func applyBackupExclusion() {
        guard let root = dataRootURL else { return }
        // Skip the write when the folder already matches the policy.
        guard BackupExclusion.isExcluded(at: root) != keepDataOutOfSystemBackups else { return }
        try? BackupExclusion.setExcluded(keepDataOutOfSystemBackups, at: root)
    }

    /// Whether the user has accepted the current version of the Terms/Privacy
    /// Policy. The first-run flow blocks on this, so the app can't be used
    /// without it (and re-appears when the terms version changes).
    var hasAcceptedCurrentLegal: Bool {
        Legal.isAccepted(acceptedLegalVersion)
    }

    /// Record acceptance of the current terms locally: the version and the
    /// moment it was accepted. Writes both to UserDefaults (the gate) and an
    /// append-only receipt in the data folder (`LegalReceipt`). This is a
    /// good-faith on-device record, not tamper-proof proof and not tied to a
    /// person's identity. Defaults are injectable for tests.
    func recordLegalAcceptance(
        version: String = Legal.currentVersion, at date: Date = Date(), license: LicenseToken? = nil
    ) {
        acceptedLegalVersion = version
        acceptedLegalDate = date
        LegalReceipt.append(
            version: version, at: date, root: dataRootURL, appVersion: Self.appVersionString,
            licenseID: license?.lid, licensee: license?.sub)
    }

    /// The app's marketing version (CFBundleShortVersionString), for stamping
    /// records. Falls back to "unknown" outside a bundle (e.g. tests).
    static var appVersionString: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
    }

    var whisperModelPath: URL { WhisperModelFile.url(for: whisperModel) }
}
