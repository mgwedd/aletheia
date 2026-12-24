import SwiftUI
import AppKit

/// The patient-wide chat in its own window rather than a sheet, so it can be
/// resized by dragging its edges, taken full screen, and closed with ⌘W like any
/// other window. One window per patient: asking again focuses the open one.
struct PatientChatWindow: View {
    static let windowID = "patient-chat"

    let patientID: UUID?

    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var integrations: Integrations

    /// The patient this window was opened for, looked up live so edits show and a
    /// deleted patient falls through to the "no longer available" view.
    static func patient(id: UUID?, in patients: [Patient]) -> Patient? {
        guard let id else { return nil }
        return patients.first { $0.id == id }
    }

    private var patient: Patient? { Self.patient(id: patientID, in: appModel.patients) }

    var body: some View {
        Group {
            if let patient {
                PatientChatView(patient: patient, chats: integrations.chats) { NSApp.keyWindow?.performClose(nil) }
                    // Another data folder may hold the same patient: start over from it.
                    .id(appModel.lastDataRootPath)
                    .patientWindowTitle(ChatWords.windowTitle(patientName: patient.name))
            } else {
                VStack(spacing: 10) {
                    Text(ChatWords.patientGone)
                        .font(Theme.Typography.headline)
                        .foregroundStyle(Theme.text.color)
                    Button("Close") { NSApp.keyWindow?.performClose(nil) }
                        .buttonStyle(.themed)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.window.color)
                .patientWindowTitle("Ask About This Patient")
            }
        }
        .frame(minWidth: 640, minHeight: 440)
    }
}
