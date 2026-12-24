import Foundation

/// Decides whether a newer version exists and should be surfaced, throttling
/// checks and honoring a "skip this version" choice. UI observes `available`;
/// polling is driven from the app on launch and on resume.
@MainActor
final class UpdateService: ObservableObject {
    /// Result of an explicit, user-initiated update check (Settings or Menu bar).
    enum ManualCheckResult: Equatable {
        case upToDate(checkedAt: Date)
        case updateAvailable(version: String)
        /// A newer version the user chose to skip.
        case skipped(version: String)
        /// A newer version whose download was already started in this run.
        case downloadStarted(version: String)
        /// A newer version that needs a newer macOS than this Mac runs.
        case needsNewerMacOS(version: String, macOS: String)
        case couldNotCheck(reason: String)

        /// What Settings shows next to Check for Updates.
        var statusText: String {
            switch self {
            case .upToDate(let checkedAt):
                let formatter = DateFormatter()
                formatter.timeStyle = .short
                return "You're up to date (checked at \(formatter.string(from: checkedAt)))"
            case .updateAvailable(let version):
                return "v\(version) available"
            case .skipped(let version):
                return "v\(version) is available. You skipped it."
            case .downloadStarted(let version):
                return "v\(version) is available. You already started its download."
            case .needsNewerMacOS(let version, let macOS):
                return "v\(version) needs macOS \(macOS) or newer"
            case .couldNotCheck:
                return "Couldn't check for updates"
            }
        }
    }

    /// Non-nil when a newer, non-skipped release is available to offer.
    @Published private(set) var available: ReleaseInfo?
    @Published private(set) var isChecking = false
    /// Outcome of the last manual check, shown in Settings. Only a newer
    /// version is surfaced elsewhere, as a banner that doesn't block the app.
    @Published private(set) var manualCheckResult: ManualCheckResult?

    private let checker: UpdateChecking
    private let installer: UpdateInstalling
    private let currentVersion: SemanticVersion
    private let macOSVersion: SemanticVersion
    private let defaults: UserDefaults
    private let minimumInterval: TimeInterval
    private var lastCheck: Date?
    /// The version whose download the user already started in this run. It isn't
    /// offered again until the app relaunches (by then it's installed, or the
    /// user chose to keep working), so the prompt doesn't come back mid-session.
    private var downloadStartedVersion: String?

    private static let skipKey = "skippedUpdateVersion"

    init(
        checker: UpdateChecking,
        installer: UpdateInstalling = GuidedDownloadInstaller(),
        currentVersion: SemanticVersion,
        macOSVersion: SemanticVersion = .currentMacOS,
        defaults: UserDefaults = .standard,
        minimumInterval: TimeInterval = 1800
    ) {
        self.checker = checker
        self.installer = installer
        self.currentVersion = currentVersion
        self.macOSVersion = macOSVersion
        self.defaults = defaults
        self.minimumInterval = minimumInterval
    }

    /// The current app version, read from the bundle (falls back to 0.0.0).
    static func bundleVersion() -> SemanticVersion {
        let raw = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        return raw.flatMap(SemanticVersion.init) ?? SemanticVersion(major: 0, minor: 0, patch: 0)
    }

    /// Checks the feed if enough time has passed (or `force`). Network/decoding
    /// failures are swallowed on automatic runs, but recorded into `manualCheckResult`
    /// when initiated manually (`force == true`).
    func checkForUpdates(force: Bool = false) async {
        guard !isChecking else { return }
        if !force, let last = lastCheck, Date().timeIntervalSince(last) < minimumInterval { return }

        isChecking = true
        lastCheck = Date()
        defer { isChecking = false }

        do {
            let release = try await checker.fetchLatest()
            guard let releaseVersion = SemanticVersion(release.version), releaseVersion > currentVersion else {
                available = nil
                if force {
                    let now = Date()
                    manualCheckResult = .upToDate(checkedAt: now)
                }
                return
            }
            if let withheld = reasonNotToOffer(release) {
                available = nil
                if force { manualCheckResult = withheld }
                return
            }
            available = release
            if force {
                manualCheckResult = .updateAvailable(version: release.version)
            }
        } catch {
            available = nil
            if force {
                let detail = (error as? URLError)?.localizedDescription ?? error.localizedDescription
                manualCheckResult = .couldNotCheck(reason: detail)
            }
        }
    }

    /// Why a newer release isn't offered, or nil when it is.
    private func reasonNotToOffer(_ release: ReleaseInfo) -> ManualCheckResult? {
        // The new copy wouldn't open, and it would have replaced this one.
        if let needed = release.minimumSystemVersion.flatMap(SemanticVersion.init), needed > macOSVersion {
            return .needsNewerMacOS(version: release.version, macOS: needed.shortDescription)
        }
        if downloadStartedVersion == release.version { return .downloadStarted(version: release.version) }
        if defaults.string(forKey: Self.skipKey) == release.version { return .skipped(version: release.version) }
        return nil
    }

    /// Starts the download and closes the prompt. The app is deliberately not
    /// quit: the therapist may have unsaved work, and a still-open prompt would
    /// block quitting (and so replacing the app from the downloaded disk image).
    func installAvailableUpdate() {
        guard let release = available else { return }
        downloadStartedVersion = release.version
        available = nil
        installer.install(release)
    }

    func skipAvailableVersion() {
        guard let release = available else { return }
        defaults.set(release.version, forKey: Self.skipKey)
        available = nil
    }

    func dismiss() {
        available = nil
    }
}
