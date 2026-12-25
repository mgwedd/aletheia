import SwiftUI

/// "SOAP note ready", in the main window's corner whichever screen is open, with
/// a button that opens the note; or "SOAP note didn't finish" for one that failed
/// after its session was closed. Nothing shows until a note ends.
struct NoteReadyToast: View {
    @ObservedObject var center: NoteReadyCenter

    var body: some View {
        Group {
            if let notice = center.notice {
                VStack(alignment: .leading, spacing: 8) {
                    Label(notice.title, systemImage: notice.isReady ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(Theme.Typography.control)
                        .foregroundStyle(notice.isReady ? Theme.ok.color : Theme.warn.color)
                        .accessibilityIdentifier("noteReady.title")
                    Text(notice.detail)
                        .font(Theme.Typography.caption)
                        .foregroundStyle(Theme.muted.color)
                        .lineLimit(1)
                    if !notice.isReady {
                        Text(NoteReadyCenter.problemMessage)
                            .font(Theme.Typography.caption)
                            .foregroundStyle(Theme.muted.color)
                    }
                    HStack {
                        Spacer(minLength: 0)
                        Button(NoteReadyCenter.dismissButton) { center.dismiss() }
                            .buttonStyle(.themed)
                        Button(notice.isReady ? NoteReadyCenter.openButton : NoteReadyCenter.openSessionButton) { center.open() }
                            .buttonStyle(.themePrimary)
                            .accessibilityIdentifier("noteReady.open")
                    }
                    .controlSize(.small)
                }
                .padding(14)
                .frame(width: 300, alignment: .leading)
                .themeCard()
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("noteReady")
                // The title holds no patient name, so it is safe to speak.
                .onAppear { SpokenNotice.post(notice.title) }
                .onChange(of: notice) { _, next in SpokenNotice.post(next.title) }
            }
        }
        .animation(.easeOut(duration: 0.15), value: center.notice)
    }
}
