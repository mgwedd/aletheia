import AppKit
import SwiftUI
import XCTest
@testable import Aletheia

/// What VoiceOver is told when something on screen changes by itself.
@MainActor
final class SpokenNoticeTests: XCTestCase {
    private var heard: [String] = []
    private var window: NSWindow!

    override func setUp() async throws {
        heard = []
        SpokenNotice.heard = { [weak self] in self?.heard.append($0) }
        window = TestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
    }

    override func tearDown() async throws {
        SpokenNotice.heard = nil
        window.orderOut(nil)
        window = nil
    }

    private func show(_ view: some View) {
        window.contentView = NSHostingView(rootView: view)
        window.orderFront(nil)
        settle()
    }

    private func settle() {
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    }

    private final class Line: ObservableObject { @Published var text: String? }

    private struct Host: View {
        @ObservedObject var line: Line
        var body: some View { Text("Line").spoken(line.text) }
    }

    func testALineIsSpokenWhenItAppearsAndWhenItChanges() {
        let line = Line()
        show(Host(line: line))
        XCTAssertEqual(heard, [], "nothing to say yet")
        line.text = "First"
        settle()
        line.text = "First"
        settle()
        XCTAssertEqual(heard, ["First"], "said once")
        line.text = "Second"
        settle()
        line.text = nil
        settle()
        XCTAssertEqual(heard, ["First", "Second"])
    }

    func testAProblemWithTheRecordingIsSpokenAsItsStripAppears() {
        show(SecurityAlertStrip(message: SecurityAlert.recordingNotSaving.message, onDismiss: {}))
        XCTAssertEqual(heard, [SecurityAlert.recordingNotSaving.message])
    }

    func testAFailedSaveIsSpoken() throws {
        show(SaveFailureStrip(subject: "note", showDoctorButton: false, onOpenDoctor: {}, onDismiss: {}))
        XCTAssertEqual(heard.count, 1)
        XCTAssertTrue(try XCTUnwrap(heard.first).hasPrefix("Couldn't save your note."))
    }

    func testSetAsideRecordingsAreSpoken() {
        show(SetAsideRecordingsStrip(count: 2, onReview: {}))
        XCTAssertEqual(heard, [SetAsideRecordings.warningText(count: 2)])
    }
}
