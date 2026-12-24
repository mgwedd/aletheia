import Foundation

/// How a single posture check reads. `secure` = the protection is on;
/// `actionRecommended` = something the user can do right now would harden things;
/// `informational` = context or a state that isn't a problem to fix (encryption
/// locked this session, a standing on-device guarantee).
enum PostureLevel {
    case secure
    case actionRecommended
    case informational
}

/// One line in the security overview.
struct PostureItem: Identifiable, Equatable {
    /// Stable key, so SwiftUI identity doesn't depend on the (localized) title.
    let id: String
    let title: String
    let level: PostureLevel
    let detail: String
}

/// Rolls the app's security-relevant state up into a plain-language checklist for
/// the Settings "Security overview". Pure and value-typed — no env objects, no
/// I/O — so the mapping from state to advice is unit-testable in isolation. The
/// view feeds it the current settings/encryption/lock state and renders the
/// result; it makes no changes itself.
enum SecurityPosture {
    /// Shown in the overview and as a banner while the log can't be written.
    static let auditWriteFailedDetail = "Aletheia couldn't write to the activity log, so recent actions may not be recorded. Check that the data folder's disk has space and is writable."

    static func evaluate(
        appLockEnabled: Bool,
        canAuthenticate: Bool,
        idleAutoLockMinutes: Int,
        encryptionEnabled: Bool,
        encryptionUnlocked: Bool,
        /// Encryption was turned on but the keystore file is gone.
        encryptionKeystoreMissing: Bool = false,
        /// False in a build without at-rest encryption (and no folder encrypted):
        /// there is nothing to turn on, so the item is left out.
        encryptionOffered: Bool = true,
        auditLogActive: Bool,
        auditLogVerifiable: Bool = true,
        /// The last attempt to write an entry failed.
        auditWriteFailed: Bool = false,
        /// The log's integrity check found a break in the chain.
        auditChainBroken: Bool = false,
        localEncryptedBackup: Bool,
        networkOnline: Bool?,
        /// Whether the data folder's volume reports as encrypted; nil = unknown.
        diskEncrypted: Bool? = nil
    ) -> [PostureItem] {
        var items: [PostureItem] = []

        // App lock (Touch ID / password on open).
        if appLockEnabled && canAuthenticate {
            items.append(PostureItem(id: "appLock", title: "App lock", level: .secure,
                detail: "The app requires Touch ID or your password to open."))
        } else if appLockEnabled {
            items.append(PostureItem(id: "appLock", title: "App lock", level: .actionRecommended,
                detail: "App lock is on, but this Mac can't authenticate. Set a login password or Touch ID so the lock can engage."))
        } else {
            items.append(PostureItem(id: "appLock", title: "App lock", level: .actionRecommended,
                detail: "Require Touch ID or your password to open the app, so notes stay behind authentication."))
        }

        // Automatic logoff (only meaningful once app lock is on): the Mac's screen
        // lock provides it; the in-app idle lock is an optional extra.
        if appLockEnabled {
            if idleAutoLockMinutes > 0 {
                items.append(PostureItem(id: "idleAutoLock", title: "Automatic logoff", level: .secure,
                    detail: "Aletheia locks when your Mac locks or sleeps, and after \(idleAutoLockMinutes) minute\(idleAutoLockMinutes == 1 ? "" : "s") without activity."))
            } else {
                items.append(PostureItem(id: "idleAutoLock", title: "Automatic logoff", level: .informational,
                    detail: "Aletheia locks when your Mac locks or sleeps, so your Mac's screen-lock setting controls it (System Settings > Lock Screen). You can also turn on an in-app idle lock in Settings."))
            }
        }

        // At-rest encryption (Tier 2).
        if encryptionKeystoreMissing {
            items.append(PostureItem(id: "encryption", title: "At-rest encryption", level: .actionRecommended,
                detail: "This folder was encrypted but its keystore is missing, so its data can't be read or saved. Restore the keystore file or choose another folder."))
        } else if encryptionEnabled && encryptionUnlocked {
            items.append(PostureItem(id: "encryption", title: "At-rest encryption", level: .secure,
                detail: "Notes, transcripts, and any kept audio are encrypted on disk."))
        } else if encryptionEnabled {
            items.append(PostureItem(id: "encryption", title: "At-rest encryption", level: .informational,
                detail: "Encryption is on for this folder; unlock with your passphrase to read its sessions."))
        } else if encryptionOffered {
            items.append(PostureItem(id: "encryption", title: "At-rest encryption", level: .actionRecommended,
                detail: "Turn on at-rest encryption for defense in depth beyond FileVault."))
        }

        // Audit log.
        let auditLevel: PostureLevel
        let auditDetail: String
        if !auditLogActive {
            auditLevel = .informational
            auditDetail = "No data folder is open. Actions are recorded in the audit log inside the data folder once it is."
        } else if auditWriteFailed {
            auditLevel = .actionRecommended
            auditDetail = Self.auditWriteFailedDetail
        } else if auditChainBroken {
            auditLevel = .actionRecommended
            auditDetail = "The log's integrity check failed, so it may have been edited or damaged. Review it in Settings > Security."
        } else if auditLogVerifiable {
            auditLevel = .secure
            auditDetail = "Security-relevant actions are recorded on this Mac (no names or clinical content)."
        } else {
            auditLevel = .actionRecommended
            auditDetail = "Security-relevant actions are recorded, but integrity is unverifiable because the signing key is unavailable."
        }
        items.append(PostureItem(id: "auditLog", title: "Audit log",
            level: auditLevel,
            detail: auditDetail))

        // Backups Aletheia makes itself ("Back up now" in Settings > Backups).
        items.append(PostureItem(id: "encryptedBackup", title: "Encrypted backup",
            level: localEncryptedBackup ? .secure : .informational,
            detail: localEncryptedBackup
                ? "An encrypted backup copy has been made, sealed with your key."
                : encryptionOffered
                    ? "No encrypted backup copy yet. Use Back Up Now in Settings > Backups to save one to a local folder, or keep Time Machine backups on an encrypted disk."
                    : "Back Up Now is not available in this version, and the data folder is kept out of Time Machine by default, so nothing backs it up until you arrange it. Turn off the exclusion in Settings > Backups and use an encrypted backup disk."))

        // FileVault: read in-process from the data folder's volume
        // (`DiskEncryptionProbe`). Unknown stays a standing recommendation.
        switch diskEncrypted {
        case .some(true):
            items.append(PostureItem(id: "fileVault", title: "FileVault", level: .secure,
                detail: "The disk holding your data folder is encrypted."))
        case .some(false):
            items.append(PostureItem(id: "fileVault", title: "FileVault", level: .actionRecommended,
                detail: "The disk holding your data folder isn't encrypted. Turn on FileVault in System Settings, or encrypt the external drive the folder is on; until then Aletheia won't add new patients, sessions or recordings."))
        case .none:
            items.append(PostureItem(id: "fileVault", title: "FileVault", level: .informational,
                detail: "Aletheia couldn't confirm whether the disk is encrypted. Check that FileVault is on in System Settings."))
        }

        // Network activity: connectivity itself is never a problem to fix here —
        // PHI never traverses the network whatever the state — so this stays
        // informational and only phrases what (if anything) leaves.
        let networkDetail: String
        switch networkOnline {
        case .some(true):
            networkDetail = "This Mac is online, but no patient data is sent. Transcription and AI run locally."
        case .some(false):
            networkDetail = "This Mac is offline. Aletheia is fully functional without a network."
        case .none:
            networkDetail = "No patient data is sent over the network. Transcription and AI run locally."
        }
        items.append(PostureItem(id: "network", title: "Network activity", level: .informational,
            detail: networkDetail))

        // Standing on-device guarantee — reassurance, always true by design.
        items.append(PostureItem(id: "onDevice", title: "On-device only", level: .secure,
            detail: "All transcription and note generation run on this Mac's own hardware."))

        return items
    }

    /// The headline level: `actionRecommended` if any item asks for action,
    /// otherwise `secure`. Informational items never downgrade the headline.
    static func overall(_ items: [PostureItem]) -> PostureLevel {
        items.contains { $0.level == .actionRecommended } ? .actionRecommended : .secure
    }

    /// The headline over the overview.
    static func headline(for level: PostureLevel) -> String {
        switch level {
        case .actionRecommended: return "Some protections could be stronger"
        case .secure: return "Your data is well protected on this Mac"
        case .informational: return "Security overview"
        }
    }

    /// The overview for the app as it is now: what the Security pane lists.
    static func current(
        settings: AppSettings,
        appModel: AppModel,
        encryption: EncryptionManager,
        canAuthenticate: Bool,
        networkOnline: Bool?
    ) -> [PostureItem] {
        evaluate(
            appLockEnabled: settings.appLockEnabled || encryption.requiresAppLock,
            canAuthenticate: canAuthenticate,
            idleAutoLockMinutes: settings.idleAutoLockMinutes,
            encryptionEnabled: encryption.isEnabled,
            encryptionUnlocked: encryption.isUnlocked,
            encryptionKeystoreMissing: encryption.isKeystoreMissing,
            encryptionOffered: SettingsAvailability.encryptionOffered(
                isEnabled: encryption.isEnabled,
                moduleInBuild: appModel.featureRegistry.contains(id: AtRestEncryptionFeatureModule.id)
            ),
            auditLogActive: appModel.audit != nil,
            auditLogVerifiable: appModel.audit?.isVerifiable ?? true,
            auditWriteFailed: appModel.auditWriteFailed,
            auditChainBroken: appModel.securityAlerts.contains { $0.id == "auditLogBroken" },
            localEncryptedBackup: settings.localEncryptedBackupEnabled,
            networkOnline: networkOnline,
            diskEncrypted: appModel.diskEncrypted
        )
    }
}
