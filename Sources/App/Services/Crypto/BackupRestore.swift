import CryptoKit
import Foundation

/// Restores an encrypted folder backup into a fresh or empty folder.
///
/// The key comes from the user's passphrase (or emergency recovery key), which
/// opens a keystore, whose key opens the archive. The keystores tried are a key file
/// the user chose, the archive's own, the one kept once per backup folder by earlier
/// versions, and the one in the current data folder. The two beside the archive can be
/// read only when the app has access to that folder: choosing the archive in a panel
/// gives access to that one file (`findsKeyFile`). A wrong passphrase, a wrong key wrapper, a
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
                return "The key file for this backup couldn't be opened. Click \(BackupRestore.chooseKeyFileButton) and choose the file saved beside the backup whose name ends in keystore.json."
            case .wrongPassphrase:
                return "That passphrase or recovery key doesn't open this backup."
            case .folderNotAllowed(let reason):
                return reason
            }
        }
    }

    static let chooseKeyFileButton = "Choose Key File…"
    static let keyFileNeeded = "Also choose this backup's key file. It was saved beside the backup, and its name ends in keystore.json."
    static let notAKeyFile = "That isn't a backup's key file. Its name ends in keystore.json, and it was saved beside the backup."

    /// Whether a key file beside `archive` can be read, so the user needn't choose it.
    static func findsKeyFile(for archive: URL) -> Bool {
        !keystores(for: archive, keyFile: nil, fallbackKeystoreRoot: nil).isEmpty
    }

    /// The keystores that may hold the key to `archive`, likeliest first.
    private static func keystores(for archive: URL, keyFile: URL?, fallbackKeystoreRoot: URL?) -> [Keystore] {
        let found = [
            keyFile.flatMap { Keystore.load(file: $0) },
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

    /// Restores `archive` into `destination` (missing or empty). `keyFile` is the key
    /// file the user chose, if any. `verdict` judges the destination (synced and
    /// network folders are refused).
    static func restore(
        archive: URL,
        keyFile: URL? = nil,
        passphrase: String,
        into destination: URL,
        fallbackKeystoreRoot: URL?,
        verdict: (URL) -> DataFolderPolicy.Verdict = { DataFolderPolicy.verdict(for: $0) }
    ) throws {
        let judged = verdict(destination)
        guard judged == .ok else { throw Failure.folderNotAllowed(judged.explanation) }
        try FolderBackupArchive.requireEmpty(destination)
        let candidates = keystores(for: archive, keyFile: keyFile, fallbackKeystoreRoot: fallbackKeystoreRoot)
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
