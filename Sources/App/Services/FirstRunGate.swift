import SwiftUI

/// Whether the Set up Aletheia sheet is up, and what the user can do about it.
/// The sheet covers the app until a data folder is chosen, setup is finished and
/// the current terms are accepted; it returns when the terms version changes.
/// Once up, it stays up until Finish setup, so completing a step never closes it.
struct FirstRunGate: Equatable {
    let heldOpen: Bool
    /// A folder was chosen but can't be reached: `DataFolderUnavailableView` is
    /// up instead, since setup would read as a first launch.
    let folderUnavailable: Bool
    let hasDataFolder: Bool
    let hasCompletedFirstRun: Bool
    let hasAcceptedCurrentTerms: Bool

    @MainActor
    /// A license issued under the current terms counts as accepting them.
    init(settings: AppSettings, licenseCoversCurrentTerms: Bool = false) {
        heldOpen = settings.setupSheetHeldOpen
        folderUnavailable = settings.dataFolderUnavailable
        hasDataFolder = settings.dataRootURL != nil
        hasCompletedFirstRun = settings.hasCompletedFirstRun
        hasAcceptedCurrentTerms = settings.hasAcceptedCurrentLegal || licenseCoversCurrentTerms
    }

    var sheetShows: Bool {
        guard !folderUnavailable else { return false }
        return heldOpen || !hasDataFolder || !hasCompletedFirstRun || !hasAcceptedCurrentTerms
    }

    /// The sheet is on screen: hold it there until Finish setup.
    @MainActor
    static func sheetAppeared(settings: AppSettings) { settings.setupSheetHeldOpen = true }

    /// Finish setup: record the acceptance at this moment, mark setup done and let the sheet close.
    @MainActor
    static func finish(settings: AppSettings, license: LicenseToken?) {
        settings.recordLegalAcceptance(license: license)
        settings.hasCompletedFirstRun = true
        settings.setupSheetHeldOpen = false
    }

    /// The sheet's presentation. The user can't close it: asking to dismiss
    /// changes nothing, so it stays up until the three requirements are met.
    @MainActor
    static func presentation(settings: AppSettings, licenseCoversCurrentTerms: @escaping () -> Bool = { false }) -> Binding<Bool> {
        Binding(get: {
            FirstRunGate(settings: settings, licenseCoversCurrentTerms: licenseCoversCurrentTerms()).sheetShows
        }, set: { _ in })
    }
}

extension FirstRunGate {
    /// When the license covers the current terms, store the same local record and
    /// receipt the in-app accept writes, so a later lapse or revocation of the
    /// license doesn't bring the setup sheet back. Does nothing if already accepted.
    @MainActor
    static func recordAcceptanceCoveredByLicense(settings: AppSettings, covers: Bool, token: LicenseToken?) {
        guard covers, !settings.hasAcceptedCurrentLegal else { return }
        settings.recordLegalAcceptance(license: token)
    }
}

/// When "Finish setup" is available, and what the footer says until it is.
enum FirstRunFinish {
    static func isEnabled(hasDataFolder: Bool, agreedToTerms: Bool) -> Bool {
        hasDataFolder && agreedToTerms
    }

    static func hint(hasDataFolder: Bool, agreedToTerms: Bool) -> String {
        if !hasDataFolder { return "Choose a data folder above to continue." }
        if !agreedToTerms { return "Accept the Terms of Service and Privacy Policy to continue." }
        return "You can finish the rest of the checklist now or any time from Settings."
    }
}

/// The "Protect your data" step of first run.
struct FirstRunEncryptionStep: Equatable {
    enum Offer: Equatable {
        case alreadyOn
        /// Recommended, with a button that opens encryption setup.
        case recommended(button: String)
        case chooseFolderFirst
    }

    let offer: Offer

    init(hasDataFolder: Bool, encryptionOn: Bool) {
        if encryptionOn {
            offer = .alreadyOn
        } else if EncryptionOnboarding.isRecommended(dataFolderChosen: hasDataFolder, alreadyEnabled: encryptionOn) {
            offer = .recommended(button: "Set Up Encryption")
        } else {
            offer = .chooseFolderFirst
        }
    }
}

/// Setup's suggestion to write each recording's summary on its own. Offered on
/// Intel Macs only, where a note takes minutes; it is a suggestion, off until
/// the person turns it on, and never blocks "Finish setup".
enum FirstRunSummaryStep {
    static let title = "After recording, write the summary automatically"
    static let detail = "Summaries take a while on this Mac. With this on, Aletheia writes each session's summary as a draft once its recording is transcribed, and sends a notification when it's ready to review."

    static func isOffered(isAppleSilicon: Bool) -> Bool { !isAppleSilicon }
}

/// What the app says when the data folder it was using can't be reached.
enum DataFolderUnavailable {
    static let title = "Your data folder can't be reached"
    static let detail = "It may be on a disk that isn't connected or is still locked. Connect the disk, then try again."
    static let moved = "If you moved the folder, choose it where it is now. Choosing a different folder opens that one instead and moves nothing."
    static let tryAgainButton = "Try Again"
    static let stillMissing = "The folder still can't be reached."
    /// When it goes away while the app has it open: reopening starts over from the folder.
    static let whileOpen = "\(title). It may be on a disk that was disconnected or locked. Connect the disk, then quit and reopen Aletheia."

    /// What covers an encrypted folder whose keystore can't be found: the keystore
    /// is lost only if the folder it belongs in is there.
    static func keystoreCover(folderIsThere: Bool) -> (title: String, detail: String) {
        guard folderIsThere else { return (title: title, detail: detail) }
        return (title: "The encryption keystore is missing",
                detail: EncryptionManager.ManagerError.keystoreMissing.localizedDescription)
    }
}

/// What the Data folder step of setup says.
enum FirstRunDataFolder {
    static let rule = "Client records stay in one folder on this Mac. It can't be in iCloud Drive, Dropbox, Google Drive, OneDrive or Box, or on a network drive, and an external disk works only if it's encrypted."
    static let recommendation = "Recommended: the standard location, a private folder on this Mac that only Aletheia uses. There's nothing else to set up."
    static let standardButton = "Use the standard location"
    static let otherButton = "Choose another folder…"
    static let backups = "Aletheia keeps this folder out of Time Machine and iCloud by default and doesn't back it up for you. To back it up, turn that off in Settings > Backups and use an encrypted disk."
    static let moveLater = "You can move it later in Settings."

    static func chosen(_ url: URL) -> String {
        if url.standardizedFileURL == AppSettings.standardDataRoot.standardizedFileURL {
            return "Client records will be kept in the standard location on this Mac."
        }
        return "Client records will be kept in \(url.path)."
    }
}
