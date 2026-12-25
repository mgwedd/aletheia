import CryptoKit
import Foundation

/// Owns the lifecycle of a data folder's encryption: whether it's on, whether
/// it's unlocked this session, and the in-memory DEK while it is. It's the one
/// object the UI talks to and the one `AppModel` consults to build the
/// `FileProtector` its stores read and write through.
///
///   ┌─ disabled ──enable(passphrase)──▶ unlocked ──lock()──┐
///   │                                       ▲              │
///   └─ lockedNeedsPassphrase ─unlock(pp)────┘◀─────────────┘
///     (keystore on disk, DEK not yet in memory this launch)
///
/// The DEK lives only in memory here and only while unlocked; `lock()` drops
/// it. Enabling and unlocking are the only ways it enters memory, and both go
/// through `Keystore`, so this type holds no cryptography of its own.
///
/// Not actor-isolated, matching `AppSettings`: every mutation happens
/// synchronously in response to a direct user action (a button in Settings or
/// first-run), so it follows the same main-thread-by-convention pattern.
final class EncryptionManager: ObservableObject {
    enum State: Equatable {
        /// No keystore in the data folder — encryption has never been turned on.
        case disabled
        /// Keystore present, but the DEK isn't in memory yet this launch.
        case lockedNeedsPassphrase
        /// DEK held; files can be read and written.
        case unlocked
        /// Encryption was turned on for this folder but its keystore is gone.
        /// Nothing can be read or written until the keystore is restored.
        case keystoreMissing
    }

    enum ManagerError: LocalizedError, Equatable {
        case noDataFolder
        case alreadyEnabled
        case notEnabled
        case locked
        case decryptionIncomplete([String])
        case keystoreMissing
        case passphraseTooShort
        case throttled(retryAfter: TimeInterval)
        case busy

        var errorDescription: String? {
            switch self {
            case .noDataFolder: return "Choose a data folder before turning on encryption."
            case .alreadyEnabled: return "Encryption is already turned on for this folder."
            case .notEnabled: return "Encryption isn't turned on for this folder."
            case .locked: return "Unlock the data with your passphrase before changing encryption."
            case .keystoreMissing:
                return "This folder was encrypted but its keystore is missing. Restore the keystore file to the data folder, or choose a different folder."
            case .passphraseTooShort:
                return "Use a passphrase of at least \(PassphraseStrength.requiredLength) characters."
            case let .throttled(retryAfter):
                return "Too many incorrect attempts. Try again in \(Int(retryAfter.rounded(.up))) seconds."
            case .busy:
                return "Wait for the recording or transcription to finish, then turn off encryption."
            case let .decryptionIncomplete(items):
                let more = items.count > 3 ? " and \(items.count - 3) more" : ""
                return "Encryption is still on: \(items.count) item(s) couldn't be decrypted, so nothing was removed. Try again. Not decrypted: \(items.prefix(3).joined(separator: ", "))\(more)."
            }
        }
    }

    @Published private(set) var state: State = .disabled {
        didSet { SessionSearch.setEncryptionLocked(state == .lockedNeedsPassphrase || state == .keystoreMissing) }
    }

    /// Why the last attempt to keep the key in this Mac's keychain failed, for
    /// the UI to show; nil after a success.
    @Published private(set) var rememberError: String?

    /// Set by `AppModel` so the stores rebuild with a fresh `FileProtector`
    /// whenever the key or on/off state changes.
    var onProtectionChanged: (() -> Void)?

    /// Called just before a lock drops the key, the last moment the folder can be written.
    var onWillLock: (() -> Void)?

    /// Set by `AppModel` to write key and key-storage changes to the activity
    /// log. Notes are fixed text; nothing about the key itself is passed.
    var recordAudit: (AuditAction, AuditDetail) -> Void = { _, _ in }

    /// Called after a passphrase change has been swapped in, never on a refusal.
    var onPassphraseChanged: (() -> Void)?

    /// Whether a recording or transcription is running or being saved. Set by the
    /// app; encryption isn't turned off meanwhile, because that work seals files
    /// with the key it started with.
    var isWritingInBackground: () -> Bool = { false }

    private let dataRootProvider: () -> URL?
    private let deviceKeys: DeviceKeyStoring
    private let defaults: UserDefaults
    private var throttle: UnlockThrottle
    private var keyReference: ProtectionKey?
    private var keyedRoot: URL?
    private var dek: SymmetricKey? {
        get { keyReference?.key }
        set {
            keyReference?.revoke()
            keyReference = newValue.map(ProtectionKey.init)
            keyedRoot = newValue == nil ? nil : dataRoot
        }
    }

    init(
        dataRootProvider: @escaping () -> URL?,
        deviceKeys: DeviceKeyStoring = KeychainDeviceKeyStore.makeDefault(),
        defaults: UserDefaults = .standard,
        throttle: UnlockThrottle = UnlockThrottle(),
        autoUnlockAtLaunch: Bool = true
    ) {
        self.dataRootProvider = dataRootProvider
        self.deviceKeys = deviceKeys
        self.defaults = defaults
        self.throttle = throttle
        refreshState()
        if autoUnlockAtLaunch { autoUnlockFromDevice() }
    }

    // MARK: - Derived state

    var dataRoot: URL? { dataRootProvider() }

    /// Whether encryption has been turned on for this folder (independent of
    /// whether it's unlocked this session): it has a keystore, or it had one
    /// that has since gone missing.
    var isEnabled: Bool {
        guard let root = dataRoot else { return false }
        return Keystore.exists(at: root) || markerPresent(at: root)
    }

    /// Encryption was turned on here but the keystore file is gone.
    var isKeystoreMissing: Bool {
        guard let root = dataRoot else { return false }
        return !Keystore.exists(at: root) && markerPresent(at: root)
    }

    /// Seconds before another passphrase attempt is allowed; 0 when one is.
    var unlockRetryDelay: TimeInterval { throttle.remainingDelay }

    // MARK: - Enabled marker

    /// Small file in the data folder, mirrored by a UserDefaults flag, written when
    /// encryption is turned on and removed only when it is turned off. If it is
    /// present without a keystore, the keystore was lost, not never created.
    static let markerFileName = ".aletheia-encryption-enabled"

    private func markerURL(_ root: URL) -> URL { root.appendingPathComponent(Self.markerFileName) }
    private func markerDefaultsKey(_ root: URL) -> String { "encryptionEnabled.\(root.standardizedFileURL.path)" }

    private func markerPresent(at root: URL) -> Bool {
        FileManager.default.fileExists(atPath: markerURL(root).path) || defaults.bool(forKey: markerDefaultsKey(root))
    }

    /// What the marker file holds while the folder's files are being converted, so
    /// a pass that was cut short is noticed at the next unlock.
    private static let convertingMark = Data("converting\n".utf8)

    private func writeMarker(at root: URL, converting: Bool = false) throws {
        try SecureFS.write(converting ? Self.convertingMark : Data("1\n".utf8), to: markerURL(root))
        defaults.set(true, forKey: markerDefaultsKey(root))
    }

    /// This Mac remembers the folder at this path as encrypted, but the folder has
    /// neither the marker file nor a keystore: encryption was turned off on another
    /// Mac, or a different folder is at the path now. Forgets the flag when nothing
    /// in the folder is sealed. Anything sealed, or anything that can't be read,
    /// keeps the folder locked as one whose keystore is missing.
    private func forgetFlagIfNothingIsSealed() {
        guard let root = dataRoot, defaults.bool(forKey: markerDefaultsKey(root)),
              !Keystore.exists(at: root),
              !FileManager.default.fileExists(atPath: markerURL(root).path) else { return }
        let scan = DataMigrator.scanForSealedItems(root: root)
        guard scan.sealed.isEmpty, scan.unchecked.isEmpty, scan.uncheckedElsewhere.isEmpty else { return }
        defaults.removeObject(forKey: markerDefaultsKey(root))
        defaults.removeObject(forKey: sealCheckedDefaultsKey(root))
    }

    /// Set once this Mac has made sure that nothing in the folder was left readable.
    private func sealCheckedDefaultsKey(_ root: URL) -> String { "encryptionSealChecked.\(root.standardizedFileURL.path)" }

    /// Throws when the marker file can't be removed: left behind after the keystore
    /// is gone, it would make a plaintext folder look like a lost keystore.
    private func clearMarker(at root: URL) throws {
        if FileManager.default.fileExists(atPath: markerURL(root).path) {
            try FileManager.default.removeItem(at: markerURL(root))
        }
        defaults.removeObject(forKey: markerDefaultsKey(root))
        defaults.removeObject(forKey: sealCheckedDefaultsKey(root))
    }

    /// Seals anything a conversion that failed or was cut short left readable.
    /// Runs before the stores are rebuilt with the key, so nothing else is writing.
    /// Looks through the folder only after such a conversion, and once for a folder
    /// this Mac hasn't checked before. A keystore without the marker file is a
    /// conversion too: turning encryption off removes the marker first.
    private func sealLeftovers(at root: URL) {
        let marker = try? Data(contentsOf: markerURL(root))
        let converting = marker == nil || marker == Self.convertingMark
        guard dek != nil, converting || !defaults.bool(forKey: sealCheckedDefaultsKey(root)),
              !DataSchema.isFromNewerApp(root: root) else { return }
        guard DataMigrator.sealPlaintext(root: root, using: protector).isComplete else { return }
        noteEverythingSealed(at: root)
    }

    private func noteEverythingSealed(at root: URL) {
        guard (try? writeMarker(at: root)) != nil else { return }
        defaults.set(true, forKey: sealCheckedDefaultsKey(root))
    }

    var isUnlocked: Bool { state == .unlocked }

    /// The protector the stores use: carries the DEK only while unlocked, so it
    /// seals/opens; otherwise it's a passthrough (encryption off) — reads of an
    /// encrypted-but-locked folder then surface `.locked` rather than garbage.
    var protector: FileProtector {
        guard isEnabled else { return .passthrough }
        return FileProtector(keyReference: keyReference, requiresKey: true)
    }

    /// Recomputes state from disk. Call on launch and whenever the data folder
    /// changes; it doesn't drop an already-held key for the same folder.
    func refreshState() {
        forgetFlagIfNothingIsSealed()
        guard isEnabled, let root = dataRoot else {
            dek = nil
            state = .disabled
            return
        }
        if keyedRoot != root { dek = nil }
        // Folders encrypted before the marker existed get one now. So does one whose
        // conversion stopped between the marker and the keystore, so the next unlock
        // looks through it.
        if Keystore.exists(at: root), !markerPresent(at: root) { try? writeMarker(at: root, converting: true) }
        if dek != nil {
            state = .unlocked
        } else {
            state = Keystore.exists(at: root) ? .lockedNeedsPassphrase : .keystoreMissing
        }
    }

    /// Explicit device-key unlock, used at launch and after successful app
    /// authentication. A state refresh or lock must never call this.
    func autoUnlockFromDevice() {
        refreshState()
        guard state == .lockedNeedsPassphrase, let root = dataRoot,
              let id = Keystore.load(from: root)?.id,
              let key = deviceKeys.load(for: id) else { return }
        dek = key
        state = .unlocked
        sealLeftovers(at: root)
        onProtectionChanged?()
        SessionSearch.openIndex()
    }

    /// The app lock must stay on: the folder is encrypted and its key sits in this
    /// Mac's keychain, so without the lock nothing but the login session stands
    /// between a reader and the records. Derived from the keystore and keychain,
    /// not from a preference that `defaults write` could flip.
    var requiresAppLock: Bool { isEnabled && isRememberedOnDevice }

    /// Whether the DEK is remembered in this Mac's keychain for auto-unlock.
    var isRememberedOnDevice: Bool {
        guard let root = dataRoot, let id = Keystore.load(from: root)?.id else { return false }
        return deviceKeys.load(for: id) != nil
    }

    /// Stores the DEK in this Mac's keychain so future launches unlock without
    /// the passphrase. Assigns the keystore a stable id on first use. Requires
    /// the folder to be unlocked.
    func rememberOnDevice() throws {
        do {
            let wasRemembered = isRememberedOnDevice
            try storeKeyOnDevice()
            rememberError = nil
            if !wasRemembered {
                recordAudit(.securitySettingChanged, .setting(AuditedSettings.rememberKeyOnMac, true))
            }
        } catch {
            rememberError = error.localizedDescription
            throw error
        }
    }

    private func storeKeyOnDevice() throws {
        guard let root = dataRoot, var keystore = Keystore.load(from: root) else { throw ManagerError.notEnabled }
        guard let dek else { throw FileProtector.ProtectorError.locked }
        let id: String
        if let existing = keystore.id {
            id = existing
        } else {
            id = UUID().uuidString
            keystore.id = id
            try keystore.write(to: root)
        }
        try deviceKeys.save(dek, for: id)
    }

    /// Removes the remembered DEK from this Mac's keychain; the folder stays
    /// encrypted and will ask for the passphrase next launch.
    func forgetOnDevice() {
        guard let root = dataRoot, let id = Keystore.load(from: root)?.id else { return }
        let wasRemembered = deviceKeys.load(for: id) != nil
        deviceKeys.delete(for: id)
        if wasRemembered {
            recordAudit(.securitySettingChanged, .setting(AuditedSettings.rememberKeyOnMac, false))
        }
    }

    // MARK: - Transitions

    /// Turns encryption on for this folder: mints a new keystore around a fresh
    /// DEK sealed under `passphrase` (and optionally an emergency `recoveryKey`),
    /// holds the DEK unlocked, and seals the folder's existing plaintext PHI.
    /// Migration is best-effort — a keyed protector reads plaintext and sealed
    /// files alike, so a partially converted folder still works and the pass can
    /// be re-run — so the result is returned for the UI to surface rather than
    /// failing the enable.
    @discardableResult
    func enable(
        passphrase: String,
        recoveryKey: String? = nil,
        iterations: Int = PassphraseKDF.defaultIterations
    ) throws -> DataMigrator.Result {
        guard let root = dataRoot else { throw ManagerError.noDataFolder }
        guard !Keystore.exists(at: root) else { throw ManagerError.alreadyEnabled }
        // A new key here would orphan whatever the lost keystore sealed.
        guard !markerPresent(at: root) else { throw ManagerError.keystoreMissing }
        guard !DataSchema.isFromNewerApp(root: root) else { throw FileProtector.ProtectorError.folderNeedsNewerApp }
        guard PassphraseStrength.meetsRequirement(passphrase) else { throw ManagerError.passphraseTooShort }
        let (keystore, dek) = try Keystore.create(
            passphrase: passphrase, recoveryKey: recoveryKey, iterations: iterations
        )
        // The keystore first: a marker with no keystore reads as a lost one, and
        // nothing is sealed yet. `refreshState` adds a marker that's missing.
        try keystore.write(to: root)
        do {
            try writeMarker(at: root, converting: true)
        } catch {
            try? clearMarker(at: root)
            try? FileManager.default.removeItem(at: root.appendingPathComponent(Keystore.fileName))
            throw error
        }
        self.dek = dek
        state = .unlocked
        let result = DataMigrator.migrate(root: root, from: .passthrough, to: protector)
        if result.isComplete { noteEverythingSealed(at: root) }
        TranscriptCompactor.clearCache()
        SessionSearch.deleteIndex()   // built while the folder was plaintext; the sweep rebuilds it
        onProtectionChanged?()
        SessionSearch.openIndex()
        return result
    }

    /// Turns encryption off: decrypts all PHI back to plaintext, and only then
    /// removes the keystore and drops the key. Everything is opened once before
    /// anything is converted, and the folder is looked through for sealed content
    /// before the key goes. If any item can't be decrypted the keystore is kept
    /// (so nothing becomes unreadable), what was converted is sealed again, and it
    /// throws. Requires the folder to be unlocked and no recording or
    /// transcription running.
    func disable() throws {
        guard let root = dataRoot, Keystore.exists(at: root) else { throw ManagerError.notEnabled }
        guard let key = dek else { throw ManagerError.locked }
        guard !isWritingInBackground() else { throw ManagerError.busy }
        guard !DataSchema.isFromNewerApp(root: root) else { throw FileProtector.ProtectorError.folderNeedsNewerApp }
        let unreadable = DataMigrator.unreadableItems(root: root, using: protector)
        guard unreadable.isEmpty else { throw ManagerError.decryptionIncomplete(unreadable) }
        let rememberedID = Keystore.load(from: root)?.id
        do {
            try writeMarker(at: root, converting: true)
            let result = DataMigrator.migrate(root: root, from: protector, to: .passthrough)
            guard result.isComplete else { throw ManagerError.decryptionIncomplete(result.failures) }
            // Revoked before the last look, so nothing can be sealed behind it.
            dek = nil
            let scan = DataMigrator.scanForSealedItems(root: root)
            let left = scan.sealed + scan.unchecked
            guard left.isEmpty else { throw ManagerError.decryptionIncomplete(left) }
            try clearMarker(at: root) // before the keystore goes, so a half-finished disable never looks like a lost keystore
            try FileManager.default.removeItem(at: root.appendingPathComponent(Keystore.fileName))
        } catch {
            sealAgain(at: root, key: key)
            throw error
        }
        // Last, so a failure above never costs the key this Mac kept. Not
        // `forgetOnDevice()`: the disable is recorded as one event.
        if let rememberedID { deviceKeys.delete(for: rememberedID) }
        state = .disabled
        snapshotReadableDatabase(at: root)
        TranscriptCompactor.clearCache()
        SessionSearch.deleteIndex()   // the folder is plaintext now, but don't leave a copy behind; the sweep rebuilds it
        onProtectionChanged?()
        SessionSearch.openIndex()
    }

    /// The safety copies made while encryption was on are sealed with a key that is
    /// now gone, so take one that opens without it. The older ones stay, and none
    /// is pruned to make room.
    private func snapshotReadableDatabase(at root: URL) {
        guard FileManager.default.fileExists(atPath: CommentStore.databaseURL(root: root).path),
              let store = CommentStore(root: root) else { return }
        var snapshots = DatabaseSnapshotManager(root: root)
        snapshots.keep = .max
        // Sorts after "pre-encryption-change", taken moments earlier.
        snapshots.makeSnapshot(of: store, reason: "readable-after-encryption-off")
    }

    /// Encryption stays on after a disable that failed: seals what it had already
    /// converted. Whatever can't be sealed now is tried again at the next unlock.
    private func sealAgain(at root: URL, key: SymmetricKey) {
        let revoked = dek == nil
        if revoked { dek = key }
        try? writeMarker(at: root, converting: true)
        sealLeftovers(at: root)
        if revoked { onProtectionChanged?() }   // the stores still hold the revoked key
    }

    /// Unlocks an already-enabled folder by recovering the DEK from `passphrase`.
    func unlock(passphrase: String) throws {
        guard let root = dataRoot, isEnabled else { throw ManagerError.notEnabled }
        guard Keystore.exists(at: root) else { throw ManagerError.keystoreMissing }
        guard let keystore = Keystore.load(from: root) else { throw Keystore.KeystoreError.malformed }
        let wait = throttle.remainingDelay
        guard wait <= 0 else { throw ManagerError.throttled(retryAfter: wait) }
        do {
            dek = try keystore.unlock(passphrase: passphrase)
        } catch {
            throttle.recordFailure()
            throw error
        }
        throttle.recordSuccess()
        state = .unlocked
        sealLeftovers(at: root)
        onProtectionChanged?()
        SessionSearch.openIndex()   // after the stores are rebuilt, so the sweep it starts reads with the new key
    }

    /// Unlocks an already-enabled folder using the 24-word emergency recovery key.
    /// Shares the passphrase throttle, so alternating between the two doesn't
    /// buy extra guesses. A mistyped word or bad checksum is caught before the
    /// keystore is tried and isn't counted.
    func unlock(recoveryKey: String) throws {
        guard let root = dataRoot, isEnabled else { throw ManagerError.notEnabled }
        guard Keystore.exists(at: root) else { throw ManagerError.keystoreMissing }
        guard let keystore = Keystore.load(from: root) else { throw Keystore.KeystoreError.malformed }
        _ = try RecoveryKey.normalizeAndValidate(recoveryKey)
        let wait = throttle.remainingDelay
        guard wait <= 0 else { throw ManagerError.throttled(retryAfter: wait) }
        do {
            dek = try keystore.unlock(recoveryKey: recoveryKey)
        } catch {
            throttle.recordFailure()
            throw error
        }
        throttle.recordSuccess()
        state = .unlocked
        sealLeftovers(at: root)
        onProtectionChanged?()
        SessionSearch.openIndex()
    }

    /// Whether the current folder's keystore contains an emergency recovery key slot.
    var hasRecoveryKey: Bool {
        guard let root = dataRoot, let keystore = Keystore.load(from: root) else { return false }
        return keystore.hasRecoveryKey
    }

    /// Replaces the existing recovery key slot with a new 24-word emergency recovery key.
    /// If no key is provided, a fresh random one is generated.
    /// Requires the folder to be unlocked.
    @discardableResult
    func replaceRecoveryKey(
        _ newKey: String? = nil,
        iterations: Int = PassphraseKDF.defaultIterations
    ) throws -> String {
        guard let root = dataRoot, var keystore = Keystore.load(from: root) else {
            throw ManagerError.notEnabled
        }
        guard !DataSchema.isFromNewerApp(root: root) else { throw FileProtector.ProtectorError.folderNeedsNewerApp }
        guard let dek else { throw FileProtector.ProtectorError.locked }
        let key = newKey ?? RecoveryKey.generate()
        let oldSlots = keystore.wrappings.filter { $0.kind == .recoveryKey }
        keystore = try keystore.addingRecoveryKeyWrapping(dek: dek, recoveryKey: key, iterations: iterations)
        for old in oldSlots {
            keystore = try keystore.removingWrapping(id: old.id)
        }
        try keystore.write(to: root)
        recordAudit(.encryptionKeyChanged, "Recovery key replaced")
        return key
    }

    /// Changes the passphrase. Needs the current passphrase (counted by the
    /// shared unlock throttle) and a new one that meets the minimum. Only the
    /// passphrase slot is re-wrapped: the data key, the recovery key slot and
    /// the files are untouched, so nothing is re-encrypted. The keystore is
    /// swapped in only after the new one has been written and verified.
    func changePassphrase(
        current: String,
        new: String,
        iterations: Int = PassphraseKDF.defaultIterations,
        beforeSwap: (() throws -> Void)? = nil
    ) throws {
        guard let root = dataRoot, isEnabled else { throw ManagerError.notEnabled }
        guard Keystore.exists(at: root) else { throw ManagerError.keystoreMissing }
        guard dek != nil else { throw ManagerError.locked }
        guard !DataSchema.isFromNewerApp(root: root) else { throw FileProtector.ProtectorError.folderNeedsNewerApp }
        guard let keystore = Keystore.load(from: root) else { throw Keystore.KeystoreError.malformed }
        let wait = throttle.remainingDelay
        guard wait <= 0 else { throw ManagerError.throttled(retryAfter: wait) }
        guard PassphraseStrength.meetsRequirement(new) else { throw ManagerError.passphraseTooShort }
        let updated: (keystore: Keystore, dek: SymmetricKey)
        do {
            updated = try keystore.replacingPassphrase(current: current, new: new, iterations: iterations)
        } catch Keystore.KeystoreError.wrongPassphrase {
            throttle.recordFailure()
            throw Keystore.KeystoreError.wrongPassphrase
        }
        throttle.recordSuccess()
        try updated.keystore.replaceOnDisk(at: root, verifyingPassphrase: new, expectedDEK: updated.dek, beforeSwap: beforeSwap)
        onPassphraseChanged?()
    }

    /// Drops the in-memory DEK; the folder stays encrypted and re-locks.
    /// Runs whenever the app lock engages, including on hide only when
    /// "Lock when hidden" is on.
    func lock() {
        guard dek != nil else { return }
        onWillLock?()
        dek = nil
        state = .lockedNeedsPassphrase
        TranscriptCompactor.clearCache()
        SessionSearch.deleteIndex()   // plaintext transcript text: gone while locked, rebuilt on unlock
        LlamaRuntime.unloadAll()   // the built-in model's KV cache holds the last transcript
        onProtectionChanged?()
    }

    /// Adds a second recovery passphrase without re-encrypting any file (a new
    /// keyslot for the same DEK). Requires the folder to be unlocked.
    func addRecoveryPassphrase(_ passphrase: String, iterations: Int = PassphraseKDF.defaultIterations) throws {
        guard let root = dataRoot, let keystore = Keystore.load(from: root) else {
            throw ManagerError.notEnabled
        }
        guard !DataSchema.isFromNewerApp(root: root) else { throw FileProtector.ProtectorError.folderNeedsNewerApp }
        guard let dek else { throw FileProtector.ProtectorError.locked }
        let updated = try keystore.addingPassphraseWrapping(dek: dek, passphrase: passphrase, iterations: iterations)
        try updated.write(to: root)
        recordAudit(.encryptionKeyChanged, "Recovery passphrase added")
    }
}
