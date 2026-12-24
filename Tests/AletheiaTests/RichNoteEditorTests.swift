import XCTest
import AppKit
import SwiftUI
@testable import Aletheia

/// The note editor driven as typing drives it: what a list marker does to the
/// line it is typed on, and what reaches the stored note.
@MainActor
final class RichNoteEditorTests: XCTestCase {
    /// Stands in for the note's owner, and counts how often it is written to.
    private final class Stored {
        var text: String
        var writes = 0
        init(_ text: String) { self.text = text }
    }

    private lazy var controller = RichNoteEditorController()
    private lazy var view = NoteTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))

    private func openNote(_ markdown: String) -> Stored {
        let stored = Stored(markdown)
        let binding = Binding<String>(get: { stored.text }, set: { stored.text = $0; stored.writes += 1 })
        controller.attach(view)
        controller.update(markdown: markdown, binding: binding, fonts: .sans)
        view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
        return stored
    }

    private func enter(_ pieces: String...) {
        for piece in pieces {
            view.insertText(piece, replacementRange: NSRange(location: NSNotFound, length: 0))
        }
    }

    func testAYearTypedAtTheStartOfALineStaysAsTyped() {
        let stored = openNote("")
        enter("1998.", " ", "First hospital stay")
        XCTAssertEqual(stored.text, "1998. First hospital stay")
        XCTAssertEqual(view.string, "1998. First hospital stay")
    }

    func testOneStartsANumberedList() {
        let stored = openNote("")
        enter("1.", " ", "Sleep")
        XCTAssertEqual(view.string, "1.\tSleep")
        XCTAssertEqual(stored.text, "1. Sleep")
    }

    func testTheNextNumberTypedAfterBulletsGoesOnWithTheList() {
        let stored = openNote("1. Sleep\n\n- wakes at 3")
        enter("\n", "2.", " ", "Work")
        XCTAssertEqual(stored.text, "1. Sleep\n\n- wakes at 3\n\n2. Work")
    }

    func testAnEditElsewhereLeavesTheNumbersAlone() {
        let stored = openNote("1. Sleep\n\n- wakes at 3\n\n2. Work\n\n1998. Moved house")
        enter("!")
        XCTAssertEqual(stored.text, "1. Sleep\n\n- wakes at 3\n\n2. Work\n\n1998. Moved house!")
    }

    /// Opening a note writes nothing back, so a signed note still matches its signature.
    func testOpeningANoteDoesNotWriteIt() {
        let note = "1. Sleep\r\n- wakes at 3\r\n2. Work\r\n\r\n1. Other"
        let stored = openNote(note)
        controller.update(markdown: stored.text, binding: .constant(stored.text), fonts: .sans)
        XCTAssertEqual(stored.writes, 0)
        XCTAssertEqual(stored.text, note)
    }
}
