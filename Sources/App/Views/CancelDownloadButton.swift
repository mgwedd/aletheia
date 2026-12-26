import SwiftUI

/// Stops a running model download. Shown beside its progress on every screen
/// that has it.
struct CancelDownloadButton: View {
    let cancel: () -> Void

    var body: some View {
        Button("Cancel", action: cancel)
            .buttonStyle(.themed)
            .controlSize(.small)
            .accessibilityLabel("Cancel download")
            .accessibilityIdentifier("model-download-cancel")
    }
}
