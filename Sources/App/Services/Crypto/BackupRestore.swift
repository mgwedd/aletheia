import CryptoKit
import Foundation

/// Restores an encrypted folder backup into a fresh or empty folder.
///
/// The key comes from the user's passphrase (or emergency recovery key), which
/// opens a keystore, whose key opens the archive. The keystores tried are the
/// archive's own key file, the one kept once per backup folder by earlier versions,
/// and the one in the current data folder. A wrong passphrase, a wrong key wrapper, a
/// damaged or altered archive, or a folder that already holds files all end in
/// an error with nothing written. Existing data is never overwritten.
enum BackupRestore {
    enum Failure: LocalizedError, Equatable {
        case keyFileMissing
        case wrongPassphrase
        case folderNotAllowed(String)

        var errorDescription: String? {
            switch self {
            case .keyFileMissing:
                return "The key file for this backup wasn't found beside it. Keep the .keystore.json file next to the backup."
            case .wrongPassphrase:
                return "That passphrase or recovery key doesn't open this backup."
            case .folderNotAllowed(let reason):
                return reason
            }
        }
    }

    /// The keystores that may hold the key to `archive`, likeliest first.
    private static func keystores(for archive: URL, fallbackKeystoreRoot: URL?) -> [Keystore] {
        let found = [
            Keystore.load(file: LocalEncryptedBackupService.keyFile(for: archive)),
            Keystore.load(from: archive.deletingLastPathComponent()),
            fallbackKeystoreRoot.flatMap { Keystore.load(from: $0) },
        ].compactMap { $0 }
        var distinct: [Keystore] = []
        for keystore in found where !distinct.contains(keystore) { distinct.append(keystore) }
        return distinct
    }

    /// Opens `keystore` with `secret`, a passphrase or an emergency recovery key.
    private static func key(in keystore: Keystore, secret: String) throws -> SymmetricKey {
        do {
            return try keystore.unlock(passphrase: secret)
        } catch Keystore.KeystoreError.wrongPassphrase {
            // On a new Mac the emergency recovery key stands in for the passphrase.
            if keystore.hasRecoveryKey, let dek = try? keystore.unlock(recoveryKey: secret) { return dek }
            throw Failure.wrongPassphrase
        }
    }

    /// Restores `archive` into `destination` (missing or empty). `verdict` judges
    /// the destination (synced and network folders are refused).
    static func restore(
        archive: URL,
        passphrase: String,
        into destination: URL,
        fallbackKeystoreRoot: URL?,
        verdict: (URL) -> DataFolderPolicy.Verdict = { DataFolderPolicy.verdict(for: $0) }
    ) throws {
        let judged = verdict(destination)
        guard judged == .ok else { throw Failure.folderNotAllowed(judged.explanation) }
        try FolderBackupArchive.requireEmpty(destination)
        let candidates = keystores(for: archive, fallbackKeystoreRoot: fallbackKeystoreRoot)
        guard !candidates.isEmpty else { throw Failure.keyFileMissing }
        // The first keystore is the one meant for this archive, so its error is the
        // one to report when none of them opens it.
        var failure: Error?
        for keystore in candidates {
            do {
                let archiveKey = try key(in: keystore, secret: passphrase)
                try FolderBackupArchive.restore(archive: archive, to: destination, using: archiveKey)
                keepOpenable(destination, with: passphrase, openedBy: keystore)
                return
            } catch let error where isAboutTheKey(error) {
                failure = failure ?? error
            }
        }
        throw failure ?? Failure.wrongPassphrase
    }

    /// Whether another keystore may still open the archive. An archive that doesn't
    /// open with a key reads as damaged; nothing was written in that case.
    private static func isAboutTheKey(_ error: Error) -> Bool {
        error is Keystore.KeystoreError || error as? Failure == .wrongPassphrase
            || error as? FolderBackupArchive.RestoreError == .damaged
    }

    /// The restored folder holds the keystore from the day of the backup. When a
    /// newer or older one opened the archive, `secret` may not open that one, so the
    /// slots of the one that worked are added. Both wrap the archive's key.
    private static func keepOpenable(_ folder: URL, with secret: String, openedBy keystore: Keystore) {
        guard var updated = Keystore.load(from: folder), updated != keystore,
              (try? key(in: updated, secret: secret)) == nil else { return }
        let present = Set(updated.wrappings.map(\.id))
        updated.wrappings += keystore.wrappings.filter { !present.contains($0.id) }
        try? updated.write(to: folder)
    }
}
