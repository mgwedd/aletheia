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

    /// Posted in this turn and not spoken yet.
    @MainActor private static var waiting: [String] = []

    /// Lines posted at the same moment (two strips, or a strip in two windows) are
    /// spoken as one, each once: a second announcement can cut off the first.
    @MainActor static func post(_ text: String) {
        #if DEBUG
        heard?(text)
        #endif
        guard !waiting.contains(text) else { return }
        waiting.append(text)
        guard waiting.count == 1 else { return }
        Task { @MainActor in
            let words = SpokenNotice.together(SpokenNotice.waiting)
            SpokenNotice.waiting = []
            guard let app = NSApp else { return }
            NSAccessibility.post(element: app, notification: .announcementRequested,
                                 userInfo: [.announcement: words, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
    }

    /// One line as it is; more of them as sentences, so each is heard as its own.
    static func together(_ lines: [String]) -> String {
        guard lines.count > 1 else { return lines.first ?? "" }
        return lines.map { $0.hasSuffix(".") ? $0 : $0 + "." }.joined(separator: " ")
    }
}

private struct SpokenNoticeModifier: ViewModifier {
    let text: String?
    @Environment(\.isPatientContentCovered) private var isCovered
    /// What was last spoken, so uncovering the window doesn't say it again.
    @State private var said: String?

    func body(content: Content) -> some View {
        content
            .onChange(of: text, initial: true) { _, _ in speak() }
            .onChange(of: isCovered) { _, _ in speak() }
    }

    @MainActor private func speak() {
        guard let text else {
            said = nil
            return
        }
        guard !isCovered, text != said else { return }
        said = text
        SpokenNotice.post(text)
    }
}

extension View {
    /// Speaks `text` when this view appears and each time the text changes; behind
    /// a lock cover, once the cover lifts.
    func spoken(_ text: String?) -> some View {
        modifier(SpokenNoticeModifier(text: text))
    }
}
