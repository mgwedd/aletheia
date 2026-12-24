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

/// Presents `DataFolderUnavailableView` on the main window until a folder is open.
struct DataFolderUnavailableSheet: ViewModifier {
    @ObservedObject var settings: AppSettings
    let appModel: AppModel
    /// Runs once a folder is open and the sheet has closed.
    let onClosed: () -> Void

    func body(content: Content) -> some View {
        content.sheet(
            // The user can't close it: only opening a folder does.
            isPresented: Binding(get: { settings.dataFolderUnavailable }, set: { _ in }),
            onDismiss: onClosed
        ) {
            DataFolderUnavailableView()
                .noWritingTools()
                .environmentObject(settings)
                .environmentObject(appModel)
        }
    }
}
