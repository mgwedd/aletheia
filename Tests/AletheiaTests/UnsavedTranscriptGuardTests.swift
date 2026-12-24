import XCTest
@testable import Aletheia

@MainActor
final class UnsavedTranscriptGuardTests: XCTestCase {
    func testDefaultsToNothingUnsaved() {
        let guardian = UnsavedTranscriptGuard()
        XCTAssertFalse(guardian.hasUnsavedEdits)
        XCTAssertTrue(guardian.save())
    }

    func testReportsAndActsOnTheAttachedSession() {
        let guardian = UnsavedTranscriptGuard()
        var edits: UnsavedEdits = .transcript
        var discarded = false
        guardian.attach(
            owner: UUID(),
            edits: { edits },
            save: { edits = []; return true },
            discard: { edits = []; discarded = true }
        )
        XCTAssertTrue(guardian.hasUnsavedEdits)
        XCTAssertTrue(guardian.save())
        XCTAssertFalse(guardian.hasUnsavedEdits)

        edits = .note
        XCTAssertTrue(guardian.hasUnsavedEdits)
        XCTAssertEqual(guardian.unsavedEdits, .note)
        guardian.discard()
        XCTAssertTrue(discarded)
        XCTAssertFalse(guardian.hasUnsavedEdits)
    }

    func testFailedSaveReportsFailureAndStaysDirty() {
        let guardian = UnsavedTranscriptGuard()
        guardian.attach(owner: UUID(), edits: { .transcript }, save: { false }, discard: {})
        XCTAssertFalse(guardian.save())
        XCTAssertTrue(guardian.hasUnsavedEdits)
    }

    func testDetachForgetsTheSession() {
        let guardian = UnsavedTranscriptGuard()
        let owner = UUID()
        guardian.attach(owner: owner, edits: { .transcript }, save: { false }, discard: {})
        guardian.detach(owner: owner)
        XCTAssertFalse(guardian.hasUnsavedEdits)
        XCTAssertTrue(guardian.save())
    }

    /// The next session's view can appear before the previous one goes away.
    func testALateDetachLeavesTheNextSessionGuarded() {
        let guardian = UnsavedTranscriptGuard()
        let first = UUID(), second = UUID()
        guardian.attach(owner: first, edits: { [] }, save: { true }, discard: {})
        guardian.attach(owner: second, edits: { .transcript }, save: { false }, discard: {})
        guardian.detach(owner: first)
        XCTAssertTrue(guardian.hasUnsavedEdits)
        XCTAssertFalse(guardian.save())
        guardian.detach(owner: second)
        XCTAssertFalse(guardian.hasUnsavedEdits)
    }

    func testThePromptNamesWhatIsUnsaved() {
        XCTAssertEqual(UnsavedEdits.transcript.promptTitle, "Save your transcript edits?")
        XCTAssertEqual(UnsavedEdits.transcript.promptMessage, "This session's transcript has changes you haven't saved.")
        XCTAssertEqual(UnsavedEdits.note.promptTitle, "Save your note edits?")
        XCTAssertEqual(UnsavedEdits.note.promptMessage, "This session's progress note has changes you haven't saved.")
        XCTAssertEqual(UnsavedEdits.comment.promptTitle, "Save your comment?")
        let both: UnsavedEdits = [.transcript, .note]
        XCTAssertEqual(both.promptTitle, "Save your edits?")
        XCTAssertEqual(both.promptMessage, "This session has changes you haven't saved: the transcript and the progress note.")
    }

    func testStashedNoteDraftIsKeptPerSessionAndFormat() {
        let id = UUID()
        UnsavedNoteDrafts.stash("S: edited", saved: "S: calm", for: id, format: .soap)
        XCTAssertNil(UnsavedNoteDrafts.take(for: id, format: .dap))
        XCTAssertNil(UnsavedNoteDrafts.take(for: UUID(), format: .soap))
        XCTAssertEqual(UnsavedNoteDrafts.take(for: id, format: .soap),
                       UnsavedNoteDrafts.Draft(text: "S: edited", original: "S: calm"))
        XCTAssertNil(UnsavedNoteDrafts.take(for: id, format: .soap), "taken once")
    }

    func testAnEditKeptInAnotherFormatIsFound() {
        let id = UUID()
        UnsavedNoteDrafts.stash("S: edited", saved: "S: calm", for: id, format: .soap)
        XCTAssertEqual(UnsavedNoteDrafts.otherFormat(than: .dap, for: id), .soap)
        XCTAssertNil(UnsavedNoteDrafts.otherFormat(than: .soap, for: id), "the shown format has its own")
        XCTAssertNil(UnsavedNoteDrafts.otherFormat(than: .dap, for: UUID()))
        _ = UnsavedNoteDrafts.take(for: id, format: .soap)
    }

    func testANoteDraftWithNothingToSaveIsForgotten() {
        let id = UUID()
        UnsavedNoteDrafts.stash("S: edited", saved: "S: calm", for: id, format: .soap)
        UnsavedNoteDrafts.stash("S: calm\n", saved: "S: calm", for: id, format: .soap)
        XCTAssertNil(UnsavedNoteDrafts.take(for: id, format: .soap))
    }

    /// Every way out of a session goes through the guard or keeps the edits.
    func testTheSessionViewGuardsAndKeepsNoteEdits() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let view = try String(
            contentsOf: root.appendingPathComponent("Sources/App/Views/SessionDetailView.swift"), encoding: .utf8)
        let leaving = try XCTUnwrap(view.components(separatedBy: ".onDisappear {").dropFirst().first?.prefix(700))
        XCTAssertTrue(leaving.contains("UnsavedTranscriptDrafts.stash("))
        XCTAssertTrue(leaving.contains("note.keepUnsavedEdit()"))
        XCTAssertTrue(leaving.contains("detach(owner: guardOwner)"))
        XCTAssertTrue(view.contains("if note.hasUnsavedEdit { edits.insert(.note) }"))
        XCTAssertTrue(view.contains("help: \"Save your edits to the note\""), "Command-S saves the note")
    }

    func testStashedDraftComesBackOnceAndOnlyWhenItDiffers() {
        let id = UUID()
        UnsavedTranscriptDrafts.stash("edited", saved: "original", for: id)
        XCTAssertEqual(UnsavedTranscriptDrafts.take(for: id), "edited")
        XCTAssertNil(UnsavedTranscriptDrafts.take(for: id), "taken once")

        UnsavedTranscriptDrafts.stash("edited", saved: "original", for: id)
        UnsavedTranscriptDrafts.stash("original", saved: "original", for: id)
        XCTAssertNil(UnsavedTranscriptDrafts.take(for: id), "a draft that matches the saved text is dropped")
    }

    func testAnEmptiedDraftIsStillRemembered() {
        let id = UUID()
        UnsavedTranscriptDrafts.stash("", saved: "original", for: id)
        XCTAssertEqual(UnsavedTranscriptDrafts.take(for: id), "")
    }
}
