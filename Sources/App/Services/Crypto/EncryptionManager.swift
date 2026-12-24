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
/// Turning encryption on or off, and finishing a conversion that was cut short,
/// rewrites every file and recording, so that part runs off the main thread as
/// `converting`. For as long as it lasts the folder is closed to everything else,
/// as when it is locked: whoever could write before is shut out and their last
/// writes are waited for before the first file is listed (`ProtectionKey`), and
/// `protector` refuses everything until it is over.
///
/// The DEK lives only in memory here and only while unlocked; `lock()` drops
/// it. Enabling and unlocking are the only ways it enters memory, and both go
/// through `Keystore`, so this type holds no cryptography of its own.
///
/// Not actor-isolated, matching `AppSettings`: every mutation happens on the main
/// thread in response to a direct user action (a button in Settings or first-run),
/// so it follows the same main-thread-by-convention pattern.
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
        /// The folder's files are being encrypted or decrypted (see `conversion`).
        case converting

        /// The folder can't be read or written now; nothing of it is shown.
        var isFolderClosed: Bool { self == .lockedNeedsPassphrase || self == .keystoreMissing || self == .converting }
    }

    /// Where a conversion of the folder is.
    struct Conversion: Equatable {
        enum Step: Equatable { case checking, decrypting, finishing, encrypting }
        let step: Step
        /// How much of the step is done, 0 to 1.
        let fraction: Double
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
        case openTwice
        case converting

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
                return "Wait for the recording or transcription to finish, and for any export or backup, then try again."
            case .openTwice:
                return "Aletheia is open twice on this Mac. Quit the other copy, then try again."
            case .converting:
                return FileProtector.ProtectorError.converting.localizedDescription
            case let .decryptionIncomplete(items):
                let more = items.count > 3 ? " and \(items.count - 3) more" : ""
                return "Encryption is still on: \(items.count) item(s) couldn't be decrypted, so nothing was removed. Try again. Not decrypted: \(items.prefix(3).joined(separator: ", "))\(more)."
            }
        }
    }

    @Published private(set) var state: State = .disabled {
        didSet { SessionSearch.setEncryptionLocked(state.isFolderClosed) }
    }

    /// How far the running conversion has come, while `state` is `converting`.
    @Published private(set) var conversion: Conversion?

    /// Why the last attempt to turn encryption off failed, for Settings to show;
    /// nil once another one starts.
    @Published private(set) var turnOffError: String?

    /// Why the last attempt to keep the key in this Mac's keychain failed, for
    /// the UI to show; nil after a success.
    @Published private(set) var rememberError: String?

    /// Set by `AppModel` so the stores rebuild with a fresh `FileProtector`
    /// whenever the key or on/off state changes.
    var onProtectionChanged: (() -> Void)?

    /// Called just before a lock drops the key or a conversion starts, the last
    /// moment the folder can be written.
    var onWillLock: (() -> Void)?

    /// Set by `AppModel` to write key and key-storage changes to the activity
    /// log. Notes are fixed text; nothing about the key itself is passed.
    var recordAudit: (AuditAction, AuditDetail) -> Void = { _, _ in }

    /// Called after a passphrase change has been swapped in, never on a refusal.
    var onPassphraseChanged: (() -> Void)?

    /// Whether a recording, transcription, export or backup is running or being
    /// saved. Set by the app; encryption isn't turned on or off meanwhile, because
    /// that work reads or writes the folder in the form it started with.
    var isWritingInBackground: () -> Bool = { false }

    /// Whether another copy of Aletheia is open on this Mac. Set by the app. The other
    /// copy holds a key of its own that nothing here can shut, so a file it sealed
    /// late would be lost with the keystore.
    var isAnotherCopyRunning: () -> Bool = { false }

    private let dataRootProvider: () -> URL?
    private let deviceKeys: DeviceKeyStoring
    private let defaults: UserDefaults
    private var throttle: UnlockThrottle
    private var keyReference: ProtectionKey?
    /// What the last lock took the key from: a write that had begun with it may still
    /// be ending when the folder is unlocked again.
    private var revokedReference: ProtectionKey?
    /// What the stores hold while encryption is off: no key, but it can be shut, so
    /// nothing readable is written behind a conversion that seals the folder.
    private var plainAccess = ProtectionKey(nil)
    private var monitor: ConversionMonitor?
    private var conversionEnded: Task<Void, Never>?
    private var keyedRoot: URL?
    private var dek: SymmetricKey? {
        get { keyReference?.key }
        set {
            if let keyReference {
                keyReference.revoke()
                revokedReference = keyReference
            }
            keyReference = newValue.map { ProtectionKey($0) }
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

    /// Another copy of Aletheia is converting the folder, or may be: nothing here may
    /// open it meanwhile. The marker is gone for a moment before the keystore is.
    private func isConvertedElsewhere(_ root: URL) -> Bool {
        let marker = try? Data(contentsOf: markerURL(root))
        return (marker == nil || marker == Self.convertingMark) && isAnotherCopyRunning()
    }

    /// Whether a conversion that failed or was cut short left anything readable.
    /// Looks through the folder only after such a conversion, and once for a folder
    /// this Mac hasn't checked before. A keystore without the marker file is a
    /// conversion too: turning encryption off removes the marker first.
    private func hasLeftovers(at root: URL) -> Bool {
        let marker = try? Data(contentsOf: markerURL(root))
        let wasConverting = marker == nil || marker == Self.convertingMark
        guard wasConverting || !defaults.bool(forKey: sealCheckedDefaultsKey(root)),
              !DataSchema.isFromNewerApp(root: root) else { return false }
        guard DataMigrator.holdsPlaintext(root: root)
                || (wasConverting && !DataMigrator.readableDatabaseCopies(root: root).isEmpty) else {
            noteEverythingSealed(at: root)
            return false
        }
        return true
    }

    /// Seals what such a conversion left readable. Runs off the main thread, with
    /// nothing else writing. Whatever can't be sealed is tried again at the next unlock.
    private func sealLeftovers(
        at root: URL, using protector: FileProtector, monitor: ConversionMonitor
    ) -> DataMigrator.Result {
        let result = DataMigrator.sealPlaintext(root: root, using: protector, monitor: monitor)
        if result.isComplete { noteEverythingSealed(at: root) }
        return result
    }

    /// The key is held: opens the folder to the stores, first finishing a
    /// conversion that was cut short.
    private func openUnlockedFolder(at root: URL) {
        guard hasLeftovers(at: root) else {
            state = .unlocked
            onProtectionChanged?()
            SessionSearch.openIndex()   // after the stores are rebuilt, so the sweep it starts reads with the new key
            return
        }
        state = .converting   // now, not when the task starts: nothing may use the folder before it
        let sealing = FileProtector(keyReference: keyReference, requiresKey: true)
        Task { @MainActor in
            let result = await convert(.encrypting, after: revokedReference) { monitor in
                self.sealLeftovers(at: root, using: sealing, monitor: monitor)
            }
            if !result.wasStopped { endConversion(as: .unlocked) }
        }
    }

    // MARK: - Converting

    var isConverting: Bool { state == .converting }

    /// Why nothing may use or change the folder now, or nil.
    var conversionRefusal: String? { isConverting ? ManagerError.converting.localizedDescription : nil }

    /// Closes the folder to everything else, runs `work` off the main thread once
    /// the writes that began before `earlier` was shut are over, and returns what it
    /// came to. The caller then opens the folder again with `endConversion`, unless
    /// the app is quitting: then it stays closed, and the next unlock finishes the job.
    @MainActor
    private func convert<Outcome: Sendable>(
        _ step: Conversion.Step, after earlier: ProtectionKey?,
        _ work: @escaping @Sendable (ConversionMonitor) -> Outcome
    ) async -> Outcome {
        let monitor = ConversionMonitor(step) { [weak self] progress in
            DispatchQueue.main.async {
                guard let self, self.isConverting else { return }
                self.conversion = progress
            }
        }
        self.monitor = monitor
        conversion = Conversion(step: step, fraction: 0)
        state = .converting
        TranscriptCompactor.clearCache()
        SessionSearch.deleteIndex()   // a readable copy of what is being converted; the sweep rebuilds it
        onProtectionChanged?()
        // Keeps the Mac awake: a long history takes a while.
        let activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiated, reason: "Encrypting or decrypting the data folder")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let running = Task.detached(priority: .userInitiated) { () -> Outcome in
            earlier?.waitForWrites()
            return work(monitor)
        }
        conversionEnded = Task { _ = await running.value }
        return await running.value
    }

    @MainActor
    private func endConversion(as next: State) {
        monitor = nil
        conversionEnded = nil
        conversion = nil
        state = next
        onProtectionChanged?()
        SessionSearch.openIndex()   // after the stores are rebuilt, so the sweep it starts reads with the new key
    }

    /// Quitting: a running conversion stops at the next file, and this returns once
    /// it has. The next unlock seals whatever is still readable, so the folder is
    /// never left half converted.
    @MainActor
    func stopConversion() async {
        monitor?.stop()
        await conversionEnded?.value
    }

    private func noteEverythingSealed(at root: URL) {
        guard (try? writeMarker(at: root)) != nil else { return }
        defaults.set(true, forKey: sealCheckedDefaultsKey(root))
    }

    var isUnlocked: Bool { state == .unlocked }

    /// The protector the stores use: carries the DEK only while unlocked, so it
    /// seals/opens; otherwise it's a passthrough (encryption off) — reads of an
    /// encrypted-but-locked folder, or one being converted, then surface `.locked`
    /// rather than garbage.
    var protector: FileProtector {
        if isConverting { return .converting }
        guard isEnabled else { return FileProtector(keyReference: plainAccess, requiresKey: false) }
        return FileProtector(keyReference: keyReference, requiresKey: true)
    }

    /// Recomputes state from disk. Call on launch and whenever the data folder
    /// changes; it doesn't drop an already-held key for the same folder. Leaves a
    /// folder that is being converted alone: what's on disk is halfway.
    func refreshState() {
        guard !isConverting else { return }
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
        guard state == .lockedNeedsPassphrase, let root = dataRoot, !isConvertedElsewhere(root),
              let id = Keystore.load(from: root)?.id,
              let key = deviceKeys.load(for: id) else { return }
        dek = key
        openUnlockedFolder(at: root)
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
    /// failing the enable. Returns when the folder is sealed; the conversion runs off
    /// the main thread (see `convert`).
    @MainActor
    @discardableResult
    func enable(
        passphrase: String,
        recoveryKey: String? = nil,
        iterations: Int = PassphraseKDF.defaultIterations
    ) async throws -> DataMigrator.Result {
        guard !isConverting else { throw ManagerError.converting }
        guard let root = dataRoot else { throw ManagerError.noDataFolder }
        guard !Keystore.exists(at: root) else { throw ManagerError.alreadyEnabled }
        // A new key here would orphan whatever the lost keystore sealed.
        guard !markerPresent(at: root) else { throw ManagerError.keystoreMissing }
        guard !DataSchema.isFromNewerApp(root: root) else { throw FileProtector.ProtectorError.folderNeedsNewerApp }
        guard PassphraseStrength.meetsRequirement(passphrase) else { throw ManagerError.passphraseTooShort }
        guard !isWritingInBackground() else { throw ManagerError.busy }
        guard !isAnotherCopyRunning() else { throw ManagerError.openTwice }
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
        onWillLock?()
        self.dek = dek
        let earlier = plainAccess
        earlier.shutOut()
        plainAccess = ProtectionKey(nil)
        let sealing = FileProtector(keyReference: keyReference, requiresKey: true)
        let result = await convert(.encrypting, after: earlier) { monitor in
            let result = DataMigrator.migrate(root: root, from: .passthrough, to: sealing, monitor: monitor)
            if result.isComplete { self.noteEverythingSealed(at: root) }
            return result
        }
        guard !result.wasStopped else { throw CancellationError() }
        endConversion(as: .unlocked)
        return result
    }

    /// Turns encryption off: decrypts all PHI back to plaintext, and only then
    /// removes the keystore and drops the key. Everything is opened once before
    /// anything is converted, and the folder is looked through for sealed content
    /// before the key goes. If any item can't be decrypted the keystore is kept
    /// (so nothing becomes unreadable), what was converted is sealed again, and it
    /// throws. Requires the folder to be unlocked and no recording, transcription,
    /// export or backup running. Returns when it is over; the work runs off the main
    /// thread (see `convert`).
    @MainActor
    func disable() async throws {
        guard !isConverting else { throw ManagerError.converting }
        guard let root = dataRoot, Keystore.exists(at: root) else { throw ManagerError.notEnabled }
        guard let key = dek else { throw ManagerError.locked }
        guard !isWritingInBackground() else { throw ManagerError.busy }
        guard !isAnotherCopyRunning() else { throw ManagerError.openTwice }
        guard !DataSchema.isFromNewerApp(root: root) else { throw FileProtector.ProtectorError.folderNeedsNewerApp }
        let rememberedID = Keystore.load(from: root)?.id
        turnOffError = nil
        onWillLock?()
        // Only the conversion holds the key from here on, so nothing can be sealed
        // behind the last look through the folder.
        let earlier = keyReference
        earlier?.shutOut()
        dek = nil
        let opening = FileProtector(key: key)
        let outcome = await convert(.checking, after: earlier) { monitor in
            self.decryptFolder(at: root, using: opening, monitor: monitor)
        }
        switch outcome {
        case .stopped:
            throw CancellationError()
        case let .failed(error):
            dek = key
            turnOffError = error.localizedDescription
            endConversion(as: .unlocked)
            throw error
        case .decrypted:
            // Last, so a failure above never costs the key this Mac kept. Not
            // `forgetOnDevice()`: the disable is recorded as one event.
            if let rememberedID { deviceKeys.delete(for: rememberedID) }
            endConversion(as: .disabled)
        }
    }

    private enum Decryption {
        case decrypted
        /// Nothing sealed was lost, and what had been converted is sealed again.
        case failed(Error)
        /// The app is quitting. The marker says that a conversion was cut short.
        case stopped
    }

    /// The part of `disable()` that runs off the main thread, up to and including
    /// the removal of the keystore.
    private func decryptFolder(
        at root: URL, using protector: FileProtector, monitor: ConversionMonitor
    ) -> Decryption {
        let unreadable = DataMigrator.unreadableItems(root: root, using: protector, monitor: monitor)
        if monitor.isStopped { return .stopped }
        guard unreadable.isEmpty else { return .failed(ManagerError.decryptionIncomplete(unreadable)) }
        do {
            try writeMarker(at: root, converting: true)
            monitor.begin(.decrypting)
            let result = DataMigrator.migrate(root: root, from: protector, to: .passthrough, monitor: monitor)
            if result.wasStopped { return .stopped }
            guard result.isComplete else { throw ManagerError.decryptionIncomplete(result.failures) }
            // One opened since the start may have unlocked the folder before the marker
            // was there to stop it. One opened from here on can't.
            guard !isAnotherCopyRunning() else { throw ManagerError.openTwice }
            monitor.begin(.finishing)
            let scan = DataMigrator.scanForSealedItems(root: root)
            let left = scan.sealed + scan.unchecked
            guard left.isEmpty else { throw ManagerError.decryptionIncomplete(left) }
            try clearMarker(at: root) // before the keystore goes, so a half-finished disable never looks like a lost keystore
            try FileManager.default.removeItem(at: root.appendingPathComponent(Keystore.fileName))
        } catch {
            // Encryption stays on: seal what was already converted.
            try? writeMarker(at: root, converting: true)
            monitor.begin(.encrypting)
            let sealed = sealLeftovers(at: root, using: protector, monitor: monitor)
            return sealed.wasStopped ? .stopped : .failed(error)
        }
        snapshotReadableDatabase(at: root)
        return .decrypted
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

    /// Unlocks an already-enabled folder by recovering the DEK from `passphrase`.
    func unlock(passphrase: String) throws {
        guard !isConverting else { throw ManagerError.converting }
        guard let root = dataRoot, isEnabled else { throw ManagerError.notEnabled }
        guard Keystore.exists(at: root) else { throw ManagerError.keystoreMissing }
        guard let keystore = Keystore.load(from: root) else { throw Keystore.KeystoreError.malformed }
        guard !isConvertedElsewhere(root) else { throw ManagerError.openTwice }
        let wait = throttle.remainingDelay
        guard wait <= 0 else { throw ManagerError.throttled(retryAfter: wait) }
        do {
            dek = try keystore.unlock(passphrase: passphrase)
        } catch {
            throttle.recordFailure()
            throw error
        }
        throttle.recordSuccess()
        openUnlockedFolder(at: root)
    }

    /// Unlocks an already-enabled folder using the 24-word emergency recovery key.
    /// Shares the passphrase throttle, so alternating between the two doesn't
    /// buy extra guesses. A mistyped word or bad checksum is caught before the
    /// keystore is tried and isn't counted.
    func unlock(recoveryKey: String) throws {
        guard !isConverting else { throw ManagerError.converting }
        guard let root = dataRoot, isEnabled else { throw ManagerError.notEnabled }
        guard Keystore.exists(at: root) else { throw ManagerError.keystoreMissing }
        guard let keystore = Keystore.load(from: root) else { throw Keystore.KeystoreError.malformed }
        guard !isConvertedElsewhere(root) else { throw ManagerError.openTwice }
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
        openUnlockedFolder(at: root)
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
        guard !isConverting else { throw ManagerError.converting }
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
        guard !isConverting else { throw ManagerError.converting }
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
    /// "Lock when hidden" is on. Not while the folder is being converted: it is
    /// closed already, and `AppLock` calls again when that is over.
    func lock() {
        guard !isConverting, dek != nil else { return }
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
        guard !isConverting else { throw ManagerError.converting }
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
