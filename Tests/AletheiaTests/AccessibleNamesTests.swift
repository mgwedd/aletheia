import AppKit
import SwiftUI
import XCTest
@testable import Aletheia

/// What VoiceOver calls the AppKit text views, which have no name of their own.
@MainActor
final class AccessibleNamesTests: XCTestCase {
    private func textView(in view: some View) throws -> NSTextView {
        let window = TestWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: view)
        window.contentView?.layoutSubtreeIfNeeded()
        func walk(_ view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap(walk) }
        let content = try XCTUnwrap(window.contentView)
        return try XCTUnwrap(walk(content).compactMap { $0 as? NSTextView }.first)
    }

    func testTheTranscriptAndTheNoteSayWhatTheyAre() throws {
        let transcript = try textView(in: TranscriptTextView(
            text: .constant("[00:01] You: Hello."), comments: [], selection: .constant(""), selectionRange: .constant(nil)))
        XCTAssertEqual(transcript.accessibilityLabel(), "Transcript")
        let note = try textView(in: NoteReaderView(
            text: "Slept well.", comments: [], selection: .constant(""), selectionRange: .constant(nil)))
        XCTAssertEqual(note.accessibilityLabel(), "Progress note")
    }
}
