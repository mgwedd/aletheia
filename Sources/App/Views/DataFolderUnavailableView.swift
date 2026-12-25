import SwiftUI

/// Shown over the app when the saved data folder can't be reached at launch,
/// most often because its disk isn't connected. It is not setup: the choice of
/// folder is kept, and connecting the disk brings everything back.
struct DataFolderUnavailableView: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var appModel: AppModel
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(DataFolderUnavailable.title)
                .font(Theme.Typography.headline)
                .foregroundStyle(Theme.text.color)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("data-folder-unavailable")
            Text(DataFolderUnavailable.detail)
                .fixedSize(horizontal: false, vertical: true)
            Text(DataFolderUnavailable.moved)
                .foregroundStyle(Theme.muted.color)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button(DataFolderUnavailable.tryAgainButton, action: tryAgain)
                    .buttonStyle(.themePrimary)
                    .keyboardShortcut(.defaultAction)
                Button(FirstRunDataFolder.otherButton, action: chooseFolder)
                    .buttonStyle(.themed)
            }
            if let message {
                Text(message)
                    .foregroundStyle(Theme.recording.color)
                    .fixedSize(horizontal: false, vertical: true)
                    .spoken(message)
            }
        }
        .font(Theme.Typography.body)
        .foregroundStyle(Theme.text.color)
        .padding(32)
        .frame(width: 540)
        .background(Theme.panel.color)
        .interactiveDismissDisabled()
    }

    private func tryAgain() {
        message = appModel.reconnectDataFolder() ? nil : DataFolderUnavailable.stillMissing
    }

    private func chooseFolder() {
        guard let url = FolderPicker.choose() else { return }
        do {
            try settings.setDataRoot(url)
            appModel.rebuildStore()
        } catch {
            message = error.localizedDescription
        }
    }
}

/// What covers the main window until the app can be used: the notice above while
/// the saved data folder can't be reached, otherwise setup. One sheet for both,
/// so setup takes the notice's place when the terms still have to be accepted.
struct LaunchSheet: View {
    @EnvironmentObject private var settings: AppSettings
    /// Whether setup is due, whatever the folder.
    let setupIsDue: () -> Bool
    /// Kept while the sheet closes, so the other one never flashes up in it.
    @State private var showsNotice: Bool

    init(folderUnavailable: Bool, setupIsDue: @escaping () -> Bool) {
        self.setupIsDue = setupIsDue
        _showsNotice = State(initialValue: folderUnavailable)
    }

    var body: some View {
        Group {
            if showsNotice {
                DataFolderUnavailableView()
            } else {
                FirstRunView()
            }
        }
        .onChange(of: settings.dataFolderUnavailable) { _, unavailable in
            if !unavailable && setupIsDue() { showsNotice = false }
        }
    }
}
