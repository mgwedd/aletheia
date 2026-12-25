import SwiftUI

/// "Restore from backup" in Settings > Backups: pick a backup file (and its key
/// file, when the app can't read the one beside it), enter the passphrase, pick an empty folder to restore into. The folder in use is never
/// touched; the app opens the restored copy when it succeeds.
struct RestoreBackupView: View {
    @EnvironmentObject private var appModel: AppModel
    @State private var archive: URL?
    @State private var keyFile: URL?
    /// No key file beside the chosen backup can be read, so it is asked for.
    @State private var needsKeyFile = false
    @State private var passphrase = ""
    @State private var running = false
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Restore from backup").eyebrowStyle()
            SettingsCaption("Restores a backup made with Back Up Now into a new, empty folder, then opens it. Your current data folder isn't changed or overwritten. You need the passphrase in use when the backup was made (or, on a new Mac, the emergency recovery key), and the key file kept beside the backup.")
            HStack(spacing: 8) {
                Button("Choose Backup…", action: chooseArchive)
                    .buttonStyle(.themed)
                    .disabled(running)
                if let archive { SettingsCaption(archive.lastPathComponent) }
                Spacer()
            }
            if needsKeyFile { keyFileRow }
            if archive != nil {
                ThemeSecureField(label: "Passphrase or recovery key", text: $passphrase)
                HStack(spacing: 8) {
                    Button("Restore Into Empty Folder…", action: restore)
                        .buttonStyle(.themed)
                        .disabled(passphrase.isEmpty || running)
                    if running { ProgressView().controlSize(.small) }
                    Spacer()
                }
            }
            if let message { SettingsCaption(message).spoken(message) }
        }
    }

    private var keyFileRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsCaption(BackupRestore.keyFileNeeded)
            HStack(spacing: 8) {
                Button(BackupRestore.chooseKeyFileButton, action: chooseKeyFile)
                    .buttonStyle(.themed)
                    .disabled(running)
                if let keyFile { SettingsCaption(keyFile.lastPathComponent) }
                Spacer()
            }
        }
    }

    private func chooseArchive() {
        guard let url = FileSaver.chooseFile(
            prompt: "Choose Backup",
            message: "Choose a backup file made with Back Up Now.",
            fileExtension: EncryptedBackupArchive.fileExtension
        ) else { return }
        archive = url
        keyFile = nil
        needsKeyFile = !BackupRestore.findsKeyFile(for: url)
        message = nil
    }

    private func chooseKeyFile() {
        // Hidden files too: earlier versions saved it under a hidden name.
        guard let url = FileSaver.chooseFile(
            prompt: "Choose Key File",
            message: BackupRestore.keyFileNeeded,
            fileExtension: "json",
            showsHiddenFiles: true
        ) else { return }
        guard Keystore.load(file: url) != nil else {
            message = BackupRestore.notAKeyFile
            return
        }
        keyFile = url
        message = nil
    }

    private func restore() {
        guard let archive,
              let folder = FileSaver.chooseFolder(
                prompt: "Restore Here",
                message: "Choose a new or empty folder on this Mac or an external disk. Don't pick iCloud Drive or another synced folder."
              ) else { return }
        running = true
        message = nil
        let model = appModel
        let secret = passphrase
        let key = keyFile
        Task {
            let outcome = await model.restoreBackup(archive: archive, keyFile: key, passphrase: secret, into: folder)
            await MainActor.run {
                running = false
                switch outcome {
                case .success(let url):
                    passphrase = ""
                    needsKeyFile = false
                    message = "Restored to \(url.lastPathComponent) and opened it."
                case .failed(let reason): message = reason
                case .notConfigured: message = "Restoring isn't available right now."
                }
            }
        }
    }
}
