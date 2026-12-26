import CryptoKit
import Foundation

/// The single choke point every PHI file read/write passes through, so
/// encryption is transparent to the stores above it.
///
/// It holds the folder's DEK when encryption is unlocked, or `nil` when
/// encryption is off — and with a `nil` key every method is a plain
/// passthrough, so the un-encrypted code path is byte-for-byte what it was
/// before encryption existed. That's what lets `Store`, `CommentStore`, and the
/// recorder route through it unconditionally.
///
/// Reads tolerate a **half-migrated folder**: a plaintext file is returned
/// as-is even while a key is held (it gets sealed on its next write), and an
/// envelope is only ever handed back decrypted. The one hard error is an
/// envelope with no key — an encrypted file read while the folder is locked —
/// which must surface, not silently look like missing content.
/// A shared, revocable reference. Store and worker copies of FileProtector do
/// not retain their own DEK; locking invalidates all of them at once. While
/// encryption is off there is no key, and the reference is only there to be shut.
final class ProtectionKey: @unchecked Sendable {
    private let lock = NSCondition()
    private var stored: SymmetricKey?
    private var shut = false
    private var writes = 0

    init(_ key: SymmetricKey?) { stored = key }

    /// Runs before each read of the key. Tests use it to lock at an exact read.
    var onRead: (@Sendable () -> Void)?

    var key: SymmetricKey? {
        onRead?()
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func revoke() {
        lock.lock()
        stored = nil
        lock.unlock()
    }

    /// The folder is about to be converted, and whoever holds this would write in
    /// the form it is leaving: from here on they can neither read nor write.
    func shutOut() {
        lock.lock()
        stored = nil
        shut = true
        lock.unlock()
    }

    var isShut: Bool {
        lock.lock()
        defer { lock.unlock() }
        return shut
    }

    /// Runs one write, from looking at the key to the file or record being in
    /// place, so `waitForWrites()` can tell when it is over. Refused once shut.
    func writing<T>(_ write: () throws -> T) throws -> T {
        lock.lock()
        guard !shut else {
            lock.unlock()
            throw FileProtector.ProtectorError.converting
        }
        writes += 1
        lock.unlock()
        defer {
            lock.lock()
            writes -= 1
            if writes == 0 { lock.broadcast() }
            lock.unlock()
        }
        return try write()
    }

    /// Returns once every write that began before `shutOut()` has ended. Blocks,
    /// so never on the main thread.
    func waitForWrites() {
        lock.lock()
        while writes > 0 { lock.wait() }
        lock.unlock()
    }
}

struct FileProtector: Sendable {
    private let keyReference: ProtectionKey?
    private let requiresKey: Bool
    /// The folder was written by a newer version of Aletheia: records in it are
    /// read as usual, and every write throws.
    private(set) var isReadOnly = false

    /// The same key, refusing writes (see `isReadOnly`).
    var readOnly: FileProtector {
        var copy = self
        copy.isReadOnly = true
        return copy
    }

    private func requireWritable() throws {
        if isReadOnly { throw ProtectorError.folderNeedsNewerApp }
        if isShut { throw ProtectorError.converting }
    }

    private var isShut: Bool { keyReference?.isShut ?? false }

    /// Runs one write to the folder (see `ProtectionKey.writing`). For writes that
    /// don't go through this type's own, such as a database record.
    func writing<T>(_ write: () throws -> T) throws -> T {
        guard let keyReference else { return try write() }
        return try keyReference.writing(write)
    }

    init(key: SymmetricKey?) {
        keyReference = key.map { ProtectionKey($0) }
        requiresKey = key != nil
    }

    init(keyReference: ProtectionKey?, requiresKey: Bool) {
        self.keyReference = keyReference
        self.requiresKey = requiresKey
    }

    private var key: SymmetricKey? { keyReference?.key }
    /// The folder key while it is held, nil once revoked by a lock. For the audit
    /// ledger, which derives its signing key from it.
    var heldKey: SymmetricKey? { key }

    /// Reject all access, including plaintext writes in a partially migrated folder.
    static let locked = FileProtector(keyReference: nil, requiresKey: true)

    /// Reject all access while the folder is being encrypted or decrypted.
    static let converting: FileProtector = {
        let nobody = ProtectionKey(nil)
        nobody.shutOut()
        return FileProtector(keyReference: nobody, requiresKey: true)
    }()

    /// The passthrough protector used everywhere encryption is off.
    static let passthrough = FileProtector(key: nil)

    var isEncrypting: Bool { key != nil }
    var requiresProtection: Bool { requiresKey }
    /// Encryption is on but the key isn't held (locked, or revoked by a lock), or
    /// the folder is being converted.
    var isLocked: Bool { (requiresKey && key == nil) || isShut }

    enum ProtectorError: LocalizedError, Equatable {
        case locked
        case sealFailed
        /// The folder is being encrypted or decrypted.
        case converting
        /// The data folder was written by a newer version, so this one doesn't change it.
        case folderNeedsNewerApp

        var errorDescription: String? {
            switch self {
            case .locked:
                return "This data is encrypted. Unlock it with your recovery passphrase to open it."
            case .sealFailed:
                return "This data could not be encrypted, so it was not saved."
            case .converting:
                return "Aletheia is encrypting or decrypting your data folder. Wait until it has finished, then try again."
            case .folderNeedsNewerApp:
                return "This folder's data was created by a newer version of Aletheia. Update Aletheia to change anything in it."
            }
        }
    }

    // MARK: - Raw data

    /// Reads and (if sealed and we hold the key) decrypts `url`. Throws
    /// `.locked` for an envelope with no key; propagates a decryption failure
    /// (wrong key / tampering) and any file-read error.
    func data(contentsOf url: URL) throws -> Data {
        if isLocked { throw ProtectorError.locked }
        let raw = try Data(contentsOf: url)
        guard DataCipher.isEnvelope(raw) else { return raw } // legacy/opted-out plaintext
        guard let key else { throw ProtectorError.locked }
        return try DataCipher.open(raw, using: key)
    }

    /// Like `data(contentsOf:)` but returns `nil` when the file is absent
    /// (mirrors the old `try? Data(contentsOf:)` "missing → nil" behavior),
    /// while still throwing on a present-but-undecryptable file.
    func dataIfPresent(at url: URL) throws -> Data? {
        if isLocked { throw ProtectorError.locked }
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try data(contentsOf: url)
    }

    /// Writes `data`, sealing it first when a key is held. The write is atomic
    /// and the file is owner-only (0600).
    func write(_ data: Data, to url: URL) throws {
        try requireWritable()
        try writing { try SecureFS.write(seal(data), to: url) }
    }

    /// Seals in memory when a key is held, otherwise returns the bytes
    /// unchanged. Used where a value is encrypted but not written to its own
    /// file (e.g. a database column).
    func seal(_ data: Data) throws -> Data {
        if isLocked { throw ProtectorError.locked }
        guard let key else {
            // Dropped since the line above: never fall back to plaintext.
            if requiresKey { throw ProtectorError.locked }
            return data
        }
        return try DataCipher.seal(data, using: key)
    }

    /// Opens an in-memory blob that may or may not be an envelope, symmetric to
    /// `seal`. A plaintext blob is returned as-is; an envelope needs the key.
    func open(_ blob: Data) throws -> Data {
        if isLocked { throw ProtectorError.locked }
        guard DataCipher.isEnvelope(blob) else { return blob }
        guard let key else { throw ProtectorError.locked }
        return try DataCipher.open(blob, using: key)
    }

    // MARK: - UTF-8 strings

    func string(contentsOf url: URL) throws -> String {
        String(decoding: try data(contentsOf: url), as: UTF8.self)
    }

    func stringIfPresent(at url: URL) throws -> String? {
        guard let data = try dataIfPresent(at: url) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    func write(_ string: String, to url: URL) throws {
        try write(Data(string.utf8), to: url)
    }

    // MARK: - Large files (audio)

    /// Seals a large file in place using the streaming `ChunkedCipher`. A no-op
    /// when encryption is off or the file is already sealed. Used for the
    /// session audio, where reading the whole recording into memory to use the
    /// one-shot cipher would be wasteful.
    func sealLargeFileInPlace(at url: URL) throws {
        try requireWritable()
        if isLocked { throw ProtectorError.locked }
        guard let key else { return }
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        guard !ChunkedCipher.isEnvelope(fileAt: url) else { return }

        try writing { try replaceLargeFile(at: url) { try ChunkedCipher.seal(fileAt: url, to: $0, using: key) } }
    }

    /// Decrypts a sealed large file in place, the reverse of `sealLargeFileInPlace`.
    /// A no-op for a file that isn't sealed.
    func openLargeFileInPlace(at url: URL) throws {
        try requireWritable()
        if isLocked { throw ProtectorError.locked }
        guard let key, ChunkedCipher.isEnvelope(fileAt: url) else { return }
        try writing { try replaceLargeFile(at: url) { try ChunkedCipher.open(fileAt: url, to: $0, using: key) } }
    }

    /// Checks that a large file can be read, writing nothing: a sealed one must
    /// open with the key from start to end.
    func verifyLargeFile(at url: URL) throws {
        if isLocked { throw ProtectorError.locked }
        guard let key, ChunkedCipher.isEnvelope(fileAt: url) else { return }
        try ChunkedCipher.verify(fileAt: url, using: key)
    }

    /// Swaps in what `write` produces. The new file is written beside the
    /// original, so the swap never crosses volumes, and is removed on failure.
    private func replaceLargeFile(at url: URL, write: (URL) throws -> Void) throws {
        let folder = url.deletingLastPathComponent()
        let temp = folder.appendingPathComponent(".\(UUID().uuidString).tmp")
        do {
            try write(temp)
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
        SecureFS.synchronizeDirectory(at: folder)
    }

    /// Seals a large file from `src` to `dst` using the streaming `ChunkedCipher`.
    /// Throws `.locked` (leaving `src` untouched) when the folder is encrypted but
    /// locked. When encryption is off or `src` is already an envelope, moves
    /// `src` to `dst`. When encrypted, seals `src` to a temporary file in `dst`'s
    /// directory and replaces or moves to `dst`.
    func sealLargeFile(from src: URL, to dst: URL) throws {
        try requireWritable()
        try writing { try placeLargeFile(from: src, to: dst) }
    }

    private func placeLargeFile(from src: URL, to dst: URL) throws {
        if isLocked { throw ProtectorError.locked }
        guard FileManager.default.fileExists(atPath: src.path) else { return }
        let parent = dst.deletingLastPathComponent()
        try SecureFS.createDirectory(at: parent)

        guard let key else {
            if requiresKey { throw ProtectorError.locked }
            if FileManager.default.fileExists(atPath: dst.path) {
                try? FileManager.default.removeItem(at: dst)
            }
            try FileManager.default.moveItem(at: src, to: dst)
            return
        }

        if ChunkedCipher.isEnvelope(fileAt: src) {
            if FileManager.default.fileExists(atPath: dst.path) {
                try? FileManager.default.removeItem(at: dst)
            }
            try FileManager.default.moveItem(at: src, to: dst)
            return
        }

        let temp = parent.appendingPathComponent(".\(UUID().uuidString).tmp")
        do {
            try ChunkedCipher.seal(fileAt: src, to: temp, using: key)
            // Don't put in place what was sealed with a key dropped meanwhile.
            if isLocked { throw ProtectorError.locked }
            if FileManager.default.fileExists(atPath: dst.path) {
                _ = try FileManager.default.replaceItemAt(dst, withItemAt: temp)
            } else {
                try FileManager.default.moveItem(at: temp, to: dst)
            }
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
        SecureFS.synchronizeDirectory(at: parent)
    }

    /// Returns a readable copy of a possibly-sealed large file. When it's a
    /// chunked envelope and we hold the key, it's decrypted to a temporary file
    /// the caller must delete (`isTemporary == true`); otherwise the original
    /// URL is returned untouched. Lets audio processing (which needs a real,
    /// seekable file) stay crypto-agnostic.
    func decryptedCopyOfLargeFile(at url: URL) throws -> (url: URL, isTemporary: Bool) {
        if isLocked { throw ProtectorError.locked }
        guard let key, ChunkedCipher.isEnvelope(fileAt: url) else { return (url, false) }
        let temp = try PrivateStaging.scratchFile(prefix: "aletheia", ext: "caf")
        do {
            try ChunkedCipher.open(fileAt: url, to: temp, using: key)
        } catch {
            // `open` creates `temp` before it authenticates the first chunk, and
            // may already have written earlier chunks when a later one fails. Don't
            // leave that partial plaintext recording behind in the scratch folder.
            PrivateStaging.remove(temp)
            throw error
        }
        return (temp, true)
    }
}

/// Field-level coding for database TEXT columns, sharing the file envelope so a
/// column and a file are protected the same way. When a key is held a value is
/// stored as base64 of the envelope; otherwise it's plain text. Decode detects
/// which it is, so a column migrates lazily just like a file.
enum FieldCipher {
    static func encode(_ text: String, using protector: FileProtector) throws -> String {
        // A revoked key still requires protection: never fall back to plaintext.
        guard protector.requiresProtection else { return text }
        do {
            return try protector.seal(Data(text.utf8)).base64EncodedString()
        } catch FileProtector.ProtectorError.locked {
            throw FileProtector.ProtectorError.locked
        } catch {
            throw FileProtector.ProtectorError.sealFailed
        }
    }

    static func decode(_ stored: String, using protector: FileProtector) throws -> String {
        guard let data = Data(base64Encoded: stored), DataCipher.isEnvelope(data) else { return stored }
        return String(decoding: try protector.open(data), as: UTF8.self)
    }
}
