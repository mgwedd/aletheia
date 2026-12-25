import Foundation

/// Remembers, across launches, that call-audio access was confirmed working
/// for *this build* of the app.
///
/// `CGPreflightScreenCaptureAccess` is cached per process and reads false
/// after any grant the system doesn't tie to the running binary (a toggle
/// switched on while the app was open, or one made to an earlier ad-hoc-signed
/// build). Trusting it alone made Aletheia forget a granted permission and go
/// back to asking. A confirmation recorded when access last worked (setup
/// granted it, or a capture started) lets later launches skip the question.
///
/// Keyed by build: a different build is a different code identity to macOS,
/// so the old confirmation no longer applies and setup must grant again.
struct CallAudioGrantStore {
    private static let key = "callAudioConfirmedBuild"
    private static let workedKey = "callAudioHasWorked"

    let defaults: UserDefaults
    let build: String

    init(defaults: UserDefaults = .standard, build: String = CallAudioGrantStore.currentBuild) {
        self.defaults = defaults
        self.build = build
    }

    static var standard: CallAudioGrantStore { CallAudioGrantStore() }

    /// Version plus build number, so each shipped build counts as its own identity.
    static var currentBuild: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "0"
        let number = info?["CFBundleVersion"] as? String ?? "0"
        return "\(version)+\(number)"
    }

    /// The build access was last confirmed for, if any.
    var confirmedBuild: String? {
        defaults.string(forKey: Self.key)
    }

    var isConfirmed: Bool {
        confirmedBuild == build
    }

    /// Whether call audio was ever confirmed on this Mac, by any build. Unlike
    /// the confirmation it survives `clear()`: it says call audio is in use here,
    /// so losing it is worth more than a quiet note.
    var hasWorkedBefore: Bool {
        defaults.bool(forKey: Self.workedKey) || confirmedBuild != nil
    }

    func confirm() {
        defaults.set(build, forKey: Self.key)
        defaults.set(true, forKey: Self.workedKey)
    }

    func clear() {
        // Noted here too: a confirmation from an older version has no such record.
        if confirmedBuild != nil { defaults.set(true, forKey: Self.workedKey) }
        defaults.removeObject(forKey: Self.key)
    }
}
