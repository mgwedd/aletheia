import XCTest
import SwiftUI
import AppKit
@testable import Aletheia

@MainActor
final class ChatStopTests: XCTestCase {
    func testStopIsShownOnlyWhileSendingAndOnlyWithAStopHandler() {
        XCTAssertEqual(ChatComposerLayout.trailingControl(isSending: false, canStop: true), .send)
        XCTAssertEqual(ChatComposerLayout.trailingControl(isSending: true, canStop: true), .stop)
        XCTAssertEqual(ChatComposerLayout.trailingControl(isSending: true, canStop: false), .send)
        XCTAssertEqual(ChatComposerLayout.trailingControl(isSending: false, canStop: false), .send)
    }

    func testEscapeStopsOnlyWhileSending() {
        XCTAssertTrue(ChatComposerLayout.escapeStops(isSending: true, canStop: true))
        XCTAssertFalse(ChatComposerLayout.escapeStops(isSending: false, canStop: true))
        XCTAssertFalse(ChatComposerLayout.escapeStops(isSending: true, canStop: false))
    }

    private struct Host: View {
        let isSending: Bool
        let onStop: () -> Void
        @State var messages: [ChatMessage] = []
        var body: some View {
            ChatPaneView(title: "this session", messages: $messages, isSending: isSending, onSend: { _ in }, onStop: onStop)
                .frame(width: 600, height: 500)
        }
    }

    private func findTextView(in view: NSView) -> ThemeTextAreaTextView? {
        if let found = view as? ThemeTextAreaTextView { return found }
        for sub in view.subviews { if let found = findTextView(in: sub) { return found } }
        return nil
    }

    private func escape(in window: NSWindow) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil,
            characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53
        )!
    }

    private func pressEscape(isSending: Bool) throws -> Int {
        var stops = 0
        let hosting = NSHostingView(rootView: Host(isSending: isSending, onStop: { stops += 1 }))
        let window = TestWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        let textView = try XCTUnwrap(findTextView(in: hosting))
        window.makeFirstResponder(textView)
        textView.keyDown(with: escape(in: window))
        return stops
    }

    func testEscapeInTheComposerStopsAGenerationInProgress() throws {
        XCTAssertEqual(try pressEscape(isSending: true), 1)
    }

    func testEscapeDoesNothingWhenIdle() throws {
        XCTAssertEqual(try pressEscape(isSending: false), 0)
    }

    private final class Shown: ObservableObject { @Published var pane = true }

    private struct ComingAndGoing: View {
        @ObservedObject var shown: Shown
        let draftID: UUID
        @State var messages: [ChatMessage] = []
        var body: some View {
            VStack {
                if shown.pane {
                    ChatPaneView(
                        title: "this session", messages: $messages, isSending: false, onSend: { _ in }, draftID: draftID)
                }
            }
            .frame(width: 600, height: 500)
        }
    }

    private func waitUntil(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    /// Another tab, session or the app lock takes the box off screen.
    func testAQuestionNotSentComesBackWithTheBox() throws {
        let id = UUID()
        UnsentQuestions.stash("What about sleep?", for: id)
        let shown = Shown()
        let hosting = NSHostingView(rootView: ComingAndGoing(shown: shown, draftID: id))
        let window = TestWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        waitUntil { findTextView(in: hosting)?.string == "What about sleep?" }
        XCTAssertEqual(findTextView(in: hosting)?.string, "What about sleep?")
        XCTAssertNil(UnsentQuestions.take(for: id), "it is in the box now")

        shown.pane = false
        var kept: String?
        waitUntil {
            kept = UnsentQuestions.take(for: id)
            return kept != nil
        }
        XCTAssertEqual(kept, "What about sleep?", "kept when the box goes")
    }

    func testBothAskSurfacesKeepWhatIsTyped() throws {
        let views = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/App/Views")
        for (file, id) in [("SessionDetailView.swift", "draftID: session.id"), ("PatientChatView.swift", "draftID: patient.id")] {
            let source = try String(contentsOf: views.appendingPathComponent(file), encoding: .utf8)
            XCTAssertTrue(source.contains(id), file)
        }
    }

    func testBothAskSurfacesWireStop() throws {
        let views = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/App/Views")
        for file in ["SessionDetailView.swift", "PatientChatView.swift"] {
            let source = try String(contentsOf: views.appendingPathComponent(file), encoding: .utf8)
            let chat = try XCTUnwrap(source.range(of: "ChatPaneView("), file)
            XCTAssertTrue(source[chat.upperBound...].prefix(800).contains("onStop:"), "\(file) must pass onStop to ChatPaneView")
        }
    }
}
