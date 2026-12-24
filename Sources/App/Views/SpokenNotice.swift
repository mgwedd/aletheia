import AppKit
import SwiftUI

/// Speaks a line through VoiceOver, for something that changes on screen
/// without taking the focus: a strip, an error under a field, a recording that
/// stops. Never put a patient's name in one; it is said aloud.
enum SpokenNotice {
    #if DEBUG
    /// Told every line posted, so a test can read what was said.
    @MainActor static var heard: ((String) -> Void)?
    #endif

    @MainActor static func post(_ text: String) {
        #if DEBUG
        heard?(text)
        #endif
        guard let app = NSApp else { return }
        NSAccessibility.post(element: app, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
}

private struct SpokenNoticeModifier: ViewModifier {
    let text: String?

    func body(content: Content) -> some View {
        content.onChange(of: text, initial: true) { _, text in
            if let text { SpokenNotice.post(text) }
        }
    }
}

extension View {
    /// Speaks `text` when this view appears and each time the text changes.
    func spoken(_ text: String?) -> some View {
        modifier(SpokenNoticeModifier(text: text))
    }
}
